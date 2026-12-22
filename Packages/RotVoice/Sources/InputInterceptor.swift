@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import RotCore
import RotPlatform
import CoreGraphics
import Foundation
import os
import Synchronization

public enum TapMode: String, Equatable, Sendable {
    case inactive
    case listenOnly
    case defaultTap
}

public struct InterceptorDecision: Equatable, Sendable {
    public let swallowEvent: Bool
    public let triggerEscape: Bool
    public let driveInterrupt: DriveInterruptEvent?
    public let hotkeyEvents: [HotkeyEvent]

    public init(
        swallowEvent: Bool = false,
        triggerEscape: Bool = false,
        driveInterrupt: DriveInterruptEvent? = nil,
        hotkeyEvents: [HotkeyEvent] = []
    ) {
        self.swallowEvent = swallowEvent
        self.triggerEscape = triggerEscape
        self.driveInterrupt = driveInterrupt
        self.hotkeyEvents = hotkeyEvents
    }
}

/// Lock-free atomic snapshot read inside the C CGEventTap callback (zero locks/allocs on macOS 15+).
private final class CallbackFlagStore: @unchecked Sendable {
    private let modern: AnyObject?
    private var lock = os_unfair_lock_s()
    private var fallbackRaw: UInt64 = 0

    // Bit layout:
    // bits 0...7:  InterceptorModalState.rawValue
    // bit 8:       swallowChord (Bool)
    // bit 9:       axTrusted (Bool)
    // bit 10:      syntheticIgnoreFlag (Bool)
    // bit 11:      isDefaultTap (Bool)
    // bits 16...23: swallowed chord's modifiers
    // bits 24...39: swallowed chord's keycode
    static func pack(modal: InterceptorModalState, chord: HotkeyChord, axTrusted: Bool, isDefaultTap: Bool) -> UInt64 {
        var v = UInt64(modal.rawValue & 0xFF)
        if chord.requiresDefaultTapToSwallow, let key = chord.keyCode {
            v |= (1 << 8) | (UInt64(chord.modifiers.rawValue & 0xFF) << 16) | (UInt64(key) << 24)
        }
        if axTrusted { v |= (1 << 9) }
        if isDefaultTap { v |= (1 << 11) }
        return v
    }

    init() {
        if #available(macOS 15.0, *) {
            self.modern = AtomicBox()
        } else {
            self.modern = nil
        }
    }

    @available(macOS 15.0, *)
    private final class AtomicBox: @unchecked Sendable {
        let value = Atomic<UInt64>(0)
    }

    @inline(__always)
    func store(_ raw: UInt64) {
        if #available(macOS 15.0, *), let box = modern as? AtomicBox {
            box.value.store(raw, ordering: .releasing)
            return
        }
        os_unfair_lock_lock(&lock)
        fallbackRaw = raw
        os_unfair_lock_unlock(&lock)
    }

    @inline(__always)
    func load() -> UInt64 {
        if #available(macOS 15.0, *), let box = modern as? AtomicBox {
            return box.value.load(ordering: .acquiring)
        }
        os_unfair_lock_lock(&lock)
        let v = fallbackRaw
        os_unfair_lock_unlock(&lock)
        return v
    }
}

/// Lock-free C-callback queue transferring compact raw events off the CGEventTap thread.
private final class EventRing: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutablePointer<RawInputEvent>
    private let modern: AnyObject?
    private var lock = os_unfair_lock_s()
    private var readIdx = 0
    private var writeIdx = 0

    init(capacity: Int = 256) {
        self.capacity = max(32, capacity)
        self.storage = .allocate(capacity: self.capacity)
        let empty = RawInputEvent(kind: .flagsChanged, timestampSeconds: 0)
        self.storage.initialize(repeating: empty, count: self.capacity)
        if #available(macOS 15.0, *) {
            self.modern = AtomicIndices()
        } else {
            self.modern = nil
        }
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    @available(macOS 15.0, *)
    private final class AtomicIndices: @unchecked Sendable {
        let read = Atomic<Int>(0)
        let write = Atomic<Int>(0)
    }

    @inline(__always)
    func push(_ event: RawInputEvent) {
        if #available(macOS 15.0, *), let idx = modern as? AtomicIndices {
            let w = idx.write.load(ordering: .relaxed)
            let r = idx.read.load(ordering: .acquiring)
            guard w - r < capacity else { return }
            storage[w % capacity] = event
            idx.write.store(w + 1, ordering: .releasing)
            return
        }
        os_unfair_lock_lock(&lock)
        if writeIdx - readIdx < capacity {
            storage[writeIdx % capacity] = event
            writeIdx += 1
        }
        os_unfair_lock_unlock(&lock)
    }

    @inline(__always)
    func pop() -> RawInputEvent? {
        if #available(macOS 15.0, *), let idx = modern as? AtomicIndices {
            let r = idx.read.load(ordering: .relaxed)
            let w = idx.write.load(ordering: .acquiring)
            guard r < w else { return nil }
            let item = storage[r % capacity]
            idx.read.store(r + 1, ordering: .releasing)
            return item
        }
        os_unfair_lock_lock(&lock)
        guard readIdx < writeIdx else {
            os_unfair_lock_unlock(&lock)
            return nil
        }
        let item = storage[readIdx % capacity]
        readIdx += 1
        os_unfair_lock_unlock(&lock)
        return item
    }
}

/// THE single `.cgSessionEventTap` for the entire Rot app (locked architecture C3).
///
/// Priority chain:
/// `Drive > Voice/Dictation > Thinking/Speaking > Consent > Focused Rot Window`.
/// Passive overlay marks stay at `.none` and NEVER steal global Escape.
public actor InputInterceptor: InputIntercepting {
    public static let driveMouseNudgeThresholdPoints: Double = 18.0
    public static let syntheticUserDataTag: Int64 = 0x4F43_4B59_32 // "OCKY2"

    private let logger = DiagnosticLogger(category: "input-interceptor")
    private let flags = CallbackFlagStore()
    private let ring = EventRing(capacity: 256)
    private let axTrustedProvider: @Sendable () -> Bool
    private let listenGrantedProvider: @Sendable () -> Bool
    /// The modifier keys physically held right now, whatever events were or weren't seen.
    private let heldModifiersProvider: @Sendable () -> ModifierSet
    private var releaseCheckTask: Task<Void, Never>?

    /// Each component declares its own state; the effective state is the highest priority one.
    /// A single shared value let speech ending during a Drive run switch off Drive's handback.
    private var modalStatesByOwner: [String: InterceptorModalState] = [:]
    private var modalState: InterceptorModalState = .none
    private var driveNudgeThreshold = InputInterceptor.driveMouseNudgeThresholdPoints
    private var hotkeyDetector: HotkeyDetector
    private var escapeHandlers: [UUID: @Sendable () -> Void] = [:]
    private var driveHandlers: [UUID: @Sendable (DriveInterruptEvent) -> Void] = [:]
    private var driveOrigin: CGPoint?
    private var syntheticTag: Int64 = InputInterceptor.syntheticUserDataTag

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapMode: TapMode = .inactive
    private var consumerTask: Task<Void, Never>?
    private var armingTimerTask: Task<Void, Never>?
    private var hotkeyContinuations: [UUID: AsyncStream<HotkeyEvent>.Continuation] = [:]

    /// Strong trampoline context owned while tap is active.
    private final class TapContext: @unchecked Sendable {
        let flags: CallbackFlagStore
        let ring: EventRing
        var syntheticTag: Int64
        /// Strong on purpose: the runtime aborts on a weak reference to a Mach port. `stop()` breaks the link.
        var tapPort: CFMachPort?
        let wakeup: @Sendable () -> Void

        init(flags: CallbackFlagStore, ring: EventRing, syntheticTag: Int64, wakeup: @escaping @Sendable () -> Void) {
            self.flags = flags
            self.ring = ring
            self.syntheticTag = syntheticTag
            self.wakeup = wakeup
        }
    }

    private var tapContext: TapContext?
    private var drainSignal: AsyncStream<Void>.Continuation?

    public init(
        profile: HotkeyProfile = .standard,
        axTrustedProvider: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
        listenGrantedProvider: @escaping @Sendable () -> Bool = { CGPreflightListenEventAccess() },
        heldModifiersProvider: @escaping @Sendable () -> ModifierSet = {
            ModifierSet(cgFlags: CGEventSource.flagsState(.combinedSessionState))
        }
    ) {
        self.hotkeyDetector = HotkeyDetector(profile: profile)
        self.axTrustedProvider = axTrustedProvider
        self.listenGrantedProvider = listenGrantedProvider
        self.heldModifiersProvider = heldModifiersProvider
    }

    public func currentModalState() -> InterceptorModalState { modalState }
    public func currentTapMode() -> TapMode { tapMode }
    public func currentProfile() -> HotkeyProfile { hotkeyDetector.profile }

    public func setSyntheticEventTag(_ tag: Int64) {
        syntheticTag = tag
        tapContext?.syntheticTag = tag
    }

    public func setDrivePointerOrigin(_ origin: CGPoint?) {
        driveOrigin = origin
    }

    public func hotkeyStream() -> AsyncStream<HotkeyEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeHotkeySubscriber(id) }
            }
            self.addHotkeySubscriber(id: id, continuation: continuation)
        }
    }

    private func addHotkeySubscriber(id: UUID, continuation: AsyncStream<HotkeyEvent>.Continuation) {
        hotkeyContinuations[id] = continuation
    }

    private func removeHotkeySubscriber(_ id: UUID) {
        hotkeyContinuations.removeValue(forKey: id)
    }

    public func setProfile(_ profile: HotkeyProfile) {
        let events = hotkeyDetector.setProfile(profile)
        for ev in events { broadcastHotkey(ev) }
        syncCallbackFlags()
        reconfigureTapIfRunning()
    }

    public func setModalState(_ state: InterceptorModalState) async {
        setModalState(state, owner: "default")
    }

    public func setModalState(_ state: InterceptorModalState, owner: String) {
        modalStatesByOwner[owner] = state == .none ? nil : state
        let effective = modalStatesByOwner.values.max() ?? .none
        guard effective != modalState else { return }
        modalState = effective
        syncCallbackFlags()
        reconfigureTapIfRunning()
    }

    public func setDriveNudgeThreshold(_ points: Double) {
        driveNudgeThreshold = max(6, points)
    }

    /// A view of this interceptor whose modal state cannot overwrite another component's.
    public nonisolated func scoped(_ owner: String) -> any InputIntercepting {
        ScopedInputInterceptor(base: self, owner: owner)
    }

    public func registerEscapeHandler(_ handler: @escaping @Sendable () -> Void) async -> UUID {
        let id = UUID()
        escapeHandlers[id] = handler
        return id
    }

    public func unregisterHandler(id: UUID) async {
        escapeHandlers.removeValue(forKey: id)
        driveHandlers.removeValue(forKey: id)
    }

    public func registerDriveInterruptHandler(_ handler: @escaping @Sendable (DriveInterruptEvent) -> Void) -> UUID {
        let id = UUID()
        driveHandlers[id] = handler
        return id
    }

    /// Chooses `.defaultTap` strictly when AX is granted AND modal state or chord swallowing requires it.
    public static func preferredTapMode(
        modalState: InterceptorModalState,
        profile: HotkeyProfile,
        axTrusted: Bool,
        listenGranted: Bool
    ) -> TapMode {
        let needsSwallow = modalState >= .consent || profile.askPTT.requiresDefaultTapToSwallow
        if axTrusted && needsSwallow {
            return .defaultTap
        }
        if listenGranted || axTrusted {
            return .listenOnly
        }
        return .inactive
    }

    /// Pure deterministic routing function used by both live consumer and unit tests.
    public static func evaluateEvent(
        _ event: RawInputEvent,
        modalState: InterceptorModalState,
        driveOrigin: CGPoint?,
        detector: inout HotkeyDetector,
        swallowAllowed: Bool,
        nudgeThreshold: Double = driveMouseNudgeThresholdPoints
    ) -> InterceptorDecision {
        // Never allow synthetic events generated by RotDrive itself to self-interrupt.
        if event.isSynthetic {
            return InterceptorDecision()
        }

        // Priority 1: Drive (highest priority).
        if modalState == .drive {
            if event.kind == .tapDisabled {
                return InterceptorDecision(driveInterrupt: .tapDisabled)
            }
            if event.kind == .keyDown && event.keyCode == 53 && event.modifiers == [.control, .option] {
                return InterceptorDecision(driveInterrupt: .emergencyStop)
            }
            // Escapes are still counted during a run so a double press is seen.
            let double = event.keyCode == 53
                ? detector.consume(event).filter { $0 == .escapeDoublePressed } : []
            if event.secureInputActive {
                return InterceptorDecision(driveInterrupt: .secureInputEnabled)
            }
            if event.kind == .keyDown && event.keyCode == 53 && event.modifiers.isEmpty {
                return InterceptorDecision(swallowEvent: swallowAllowed, triggerEscape: true, driveInterrupt: .escape, hotkeyEvents: double)
            }
            // Any real typing means the user has taken over. Modifier changes alone are ignored.
            if event.kind == .keyDown {
                return InterceptorDecision(driveInterrupt: .userKey)
            }
            if event.kind == .mouseDown {
                return InterceptorDecision(driveInterrupt: .mouseClick(event.location))
            }
            if event.kind == .scrollWheel {
                return InterceptorDecision(driveInterrupt: .scroll(deltaY: event.scrollDeltaY))
            }
            if event.kind == .mouseMoved, let origin = driveOrigin {
                let dist = hypot(Double(event.location.x - origin.x), Double(event.location.y - origin.y))
                if dist >= nudgeThreshold {
                    return InterceptorDecision(driveInterrupt: .mouseNudge(distancePoints: dist, location: event.location))
                }
            }
            return InterceptorDecision()
        }

        // Route keyboard/modifier events through HotkeyDetector.
        let hotkeyEvents = detector.consume(event)

        // Escape priority: ONLY steal global Escape when Rot owns an active modal state (> .none).
        // Passive overlays & passive overlay marks remain `.none` so Escape goes to Vim/browser/etc.
        let isEscape = event.kind == .keyDown && event.keyCode == 53 && event.modifiers.isEmpty
        if isEscape {
            guard modalState > .none else {
                return InterceptorDecision(hotkeyEvents: hotkeyEvents.filter { $0 == .escapeDoublePressed })
            }
            let shouldSwallow = swallowAllowed && modalState >= .consent
            return InterceptorDecision(
                swallowEvent: shouldSwallow,
                triggerEscape: true,
                hotkeyEvents: [.escapePressed] + hotkeyEvents.filter { $0 == .escapeDoublePressed }
            )
        }

        // Swallow Option+Space NBSP only when `.defaultTap` is allowed and ask chord matched.
        let swallowChord = swallowAllowed
            && detector.profile.askPTT.requiresDefaultTapToSwallow
            && event.kind == .keyDown
            && event.keyCode == detector.profile.askPTT.keyCode
            && event.modifiers == detector.profile.askPTT.modifiers

        return InterceptorDecision(
            swallowEvent: swallowChord,
            triggerEscape: false,
            hotkeyEvents: hotkeyEvents
        )
    }

    public func start() -> Bool {
        guard eventTap == nil else { return true }
        let desired = Self.preferredTapMode(
            modalState: modalState,
            profile: hotkeyDetector.profile,
            axTrusted: axTrustedProvider(),
            listenGranted: listenGrantedProvider()
        )
        guard desired != .inactive else {
            logger.warning("input_tap_permission_missing")
            tapMode = .inactive
            return false
        }
        return installTap(mode: desired)
    }

    public func stop() {
        armingTimerTask?.cancel()
        armingTimerTask = nil
        removeTap()
        releaseEverything()
        syncCallbackFlags()
    }

    /// Ends any recording in progress. Dropping these events would leave the microphone on.
    private func releaseEverything() {
        releaseCheckTask?.cancel()
        releaseCheckTask = nil
        for event in hotkeyDetector.reset() { broadcastHotkey(event) }
    }

    /// Takes the tap down but remembers which keys are held, so it can be put back mid-press.
    private func removeTap() {
        consumerTask?.cancel()
        consumerTask = nil
        drainSignal?.finish()
        drainSignal = nil

        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let retired = tapContext {
            tapContext = nil
            // The callback runs on the main run loop and may be mid-flight. Let go only after it has returned.
            DispatchQueue.main.async {
                retired.tapPort = nil
            }
        }
        tapMode = .inactive
    }

    /// Letting go of the keys must always end a push-to-talk, even if that one event was missed
    /// while the tap was being replaced or macOS had switched it off.
    private func watchForRelease() {
        releaseCheckTask?.cancel()
        releaseCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self, await self.releaseIfLetGo() else { return }
            }
        }
    }

    /// Returns whether the keys are still being held.
    private func releaseIfLetGo() -> Bool {
        let chord: HotkeyChord
        switch hotkeyDetector.phase {
        case .listeningAsk: chord = hotkeyDetector.profile.askPTT
        case .listeningDictate: chord = hotkeyDetector.profile.dictatePTT
        case .idle, .armingAsk: return false
        }
        guard !heldModifiersProvider().isSuperset(of: chord.modifiers) else { return true }
        logger.info("hotkey_release_recovered")
        releaseEverything()
        return false
    }

    /// Directly feeds a raw event into the live routing pipeline (used by tests & local key monitors).
    @discardableResult
    public func injectForEvaluation(_ event: RawInputEvent, swallowAllowed: Bool? = nil) -> InterceptorDecision {
        let canSwallow = swallowAllowed ?? (tapMode == .defaultTap)
        let decision = Self.evaluateEvent(
            event,
            modalState: modalState,
            driveOrigin: driveOrigin,
            detector: &hotkeyDetector,
            swallowAllowed: canSwallow,
            nudgeThreshold: driveNudgeThreshold
        )
        dispatch(decision)
        return decision
    }

    private func syncCallbackFlags() {
        let packed = CallbackFlagStore.pack(
            modal: modalState,
            chord: hotkeyDetector.profile.askPTT,
            axTrusted: axTrustedProvider(),
            isDefaultTap: tapMode == .defaultTap
        )
        flags.store(packed)
    }

    private func reconfigureTapIfRunning() {
        guard eventTap != nil else { return }
        let desired = Self.preferredTapMode(
            modalState: modalState,
            profile: hotkeyDetector.profile,
            axTrusted: axTrustedProvider(),
            listenGranted: listenGrantedProvider()
        )
        if desired != tapMode && desired != .inactive {
            removeTap()
            if !installTap(mode: desired) { releaseEverything() }
            syncCallbackFlags()
        }
    }

    private func installTap(mode: TapMode) -> Bool {
        let (signalStream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.drainSignal = continuation

        let context = TapContext(flags: flags, ring: ring, syntheticTag: syntheticTag) {
            continuation.yield(())
        }
        self.tapContext = context

        let maskEvents: [CGEventType] = [
            .flagsChanged, .keyDown, .keyUp,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .mouseMoved, .scrollWheel
        ]
        let mask = maskEvents.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let options: CGEventTapOptions = (mode == .defaultTap) ? .defaultTap : .listenOnly

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let ctx = Unmanaged<TapContext>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = ctx.tapPort {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
                ctx.ring.push(RawInputEvent(
                    kind: .tapDisabled,
                    timestampSeconds: Double(event.timestamp) / 1_000_000_000
                ))
                ctx.wakeup()
                return Unmanaged.passUnretained(event)
            }

            let packed = ctx.flags.load()
            let modalRaw = Int(packed & 0xFF)
            let swallowChord = (packed & (1 << 8)) != 0
            let chordMods = ModifierSet(rawValue: UInt32((packed >> 16) & 0xFF))
            let chordKey = UInt16(truncatingIfNeeded: packed >> 24)
            let isDefaultTap = (packed & (1 << 11)) != 0
            let isSynthetic = event.getIntegerValueField(.eventSourceUserData) == ctx.syntheticTag

            let kind: InterceptorKeyEventKind
            switch type {
            case .flagsChanged: kind = .flagsChanged
            case .keyDown: kind = .keyDown
            case .keyUp: kind = .keyUp
            case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
            case .mouseMoved:
                // Only enqueue mouse moves while Drive is active (zero overhead otherwise).
                if modalRaw != InterceptorModalState.drive.rawValue {
                    return Unmanaged.passUnretained(event)
                }
                kind = .mouseMoved
            case .scrollWheel: kind = .scrollWheel
            default: return Unmanaged.passUnretained(event)
            }

            let isKey = kind == .flagsChanged || kind == .keyDown || kind == .keyUp
            let keyCode = isKey ? UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)) : 0
            let mods = ModifierSet(cgFlags: event.flags)
            let scrollY = kind == .scrollWheel ? event.getDoubleValueField(.scrollWheelEventDeltaAxis1) : 0

            let raw = RawInputEvent(
                kind: kind,
                keyCode: keyCode,
                modifiers: mods,
                location: event.location,
                scrollDeltaY: scrollY,
                timestampSeconds: Double(event.timestamp) / 1_000_000_000,
                isSynthetic: isSynthetic,
                secureInputActive: (modalRaw == InterceptorModalState.drive.rawValue) ? IsSecureEventInputEnabled() : false
            )
            ctx.ring.push(raw)
            ctx.wakeup()

            // Lock-free swallow check (never blocks on MainActor!).
            if isDefaultTap && !isSynthetic {
                if kind == .keyDown && keyCode == 53 && mods.isEmpty && modalRaw >= InterceptorModalState.consent.rawValue {
                    return nil
                }
                if swallowChord && kind == .keyDown && keyCode == chordKey && mods == chordMods {
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ) else {
            logger.error("input_tap_create_failed", detail: "mode=\(mode.rawValue)")
            tapContext = nil
            drainSignal = nil
            tapMode = .inactive
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            tapContext = nil
            drainSignal = nil
            tapMode = .inactive
            return false
        }

        context.tapPort = tap
        self.eventTap = tap
        self.runLoopSource = source
        self.tapMode = mode
        syncCallbackFlags()

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        consumerTask = Task { [weak self] in
            for await _ in signalStream {
                await self?.drainEvents()
            }
        }
        logger.info("input_tap_started", detail: "mode=\(mode.rawValue)")
        return true
    }

    private func drainEvents() {
        while let raw = ring.pop() {
            _ = injectForEvaluation(raw)
        }
    }

    private func dispatch(_ decision: InterceptorDecision) {
        if let driveEvent = decision.driveInterrupt {
            let handlers = Array(driveHandlers.values)
            for handler in handlers { handler(driveEvent) }
        }
        if decision.triggerEscape {
            let handlers = Array(escapeHandlers.values)
            for handler in handlers { handler() }
        }
        for ev in decision.hotkeyEvents {
            switch ev {
            case .askArming:
                scheduleArmingPromotion()
            case .askArmCancelled, .askPressed, .askReleased, .askHandsFreeToggle:
                armingTimerTask?.cancel()
                armingTimerTask = nil
            default:
                break
            }
            broadcastHotkey(ev)
        }
    }

    private func scheduleArmingPromotion() {
        armingTimerTask?.cancel()
        let delayMs = hotkeyDetector.profile.armingDebounceMs
        armingTimerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
            await self.promoteArmingIfDue()
        }
    }

    private func promoteArmingIfDue() {
        let events = hotkeyDetector.tick(now: ProcessInfo.processInfo.systemUptime)
        for ev in events { broadcastHotkey(ev) }
    }

    private func broadcastHotkey(_ event: HotkeyEvent) {
        if event == .askPressed || event == .dictatePressed { watchForRelease() }
        for cont in hotkeyContinuations.values {
            cont.yield(event)
        }
    }
}

private struct ScopedInputInterceptor: InputIntercepting {
    let base: InputInterceptor
    let owner: String

    func setModalState(_ state: InterceptorModalState) async {
        await base.setModalState(state, owner: owner)
    }

    func registerEscapeHandler(_ handler: @escaping @Sendable () -> Void) async -> UUID {
        await base.registerEscapeHandler(handler)
    }

    func unregisterHandler(id: UUID) async {
        await base.unregisterHandler(id: id)
    }
}
