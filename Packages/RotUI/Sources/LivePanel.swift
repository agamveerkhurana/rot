import AppKit
import RotCore
import Combine
import SwiftUI

/// The words being spoken right now. The first `spoken` of them have been heard.
public struct LiveCaption: Equatable, Sendable {
    public var text: String
    public var spoken: Int
    public init(text: String, spoken: Int = 0) {
        self.text = text
        self.spoken = spoken
    }
}

@MainActor
public final class LiveViewModel: ObservableObject {
    @Published public var phase: LivePhase = .listening
    @Published public var level: Double = 0
    /// Words heard so far.
    @Published public var partial = ""
    @Published public var reply = "" {
        didSet {
            if !reply.isEmpty { partial = "" }
            restartReading()
        }
    }
    /// While the reply is spoken the bubble shows this instead of all of it.
    @Published public var caption: LiveCaption? {
        didSet {
            if caption != nil { partial = "" }
            // Reading starts when the voice is done.
            if (caption == nil) != (oldValue == nil) { restartReading() }
        }
    }
    @Published public var replyStyle = LiveTextStyle()
    @Published public var isTyping = false {
        didSet {
            guard isTyping != oldValue else { return }
            typingHook?(isTyping)
            onTypingChanged?(isTyping)
        }
    }
    @Published public var draft = ""
    @Published public var consent: ConsentRequest? {
        // A card waiting for an answer must not sit under a live keyboard.
        didSet { if consent != nil { isTyping = false } }
    }
    @Published public var error: AppError?
    @Published var replyFaded = false
    @Published var dock: LiveDock = .center

    public var onStop: (() -> Void)?
    public var onSubmit: ((String) -> Void)?
    public var onToggleMute: (() -> Void)?
    public var onTypingChanged: ((Bool) -> Void)?
    public var onConsent: ((ConsentRequest, ConsentDecision) -> Void)?
    public var onOpenSettings: (() -> Void)?

    var typingHook: ((Bool) -> Void)?
    var replyHovered = false { didSet { if !replyHovered, oldValue, readingOver { replyFaded = true } } }
    private var readingOver = false
    private var reading: Task<Void, Never>?

    public init() {}

    static func readingTime(_ text: String) -> Double {
        let words = text.split(whereSeparator: \.isWhitespace).count
        return min(30, max(4, 2 + Double(words) * 0.32))
    }

    private func restartReading() {
        reading?.cancel()
        readingOver = false
        replyFaded = false
        guard !reply.isEmpty, caption == nil else { return }
        let seconds = Self.readingTime(reply)
        reading = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            readingOver = true
            if !replyHovered { replyFaded = true }
        }
    }

    func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, consent == nil else { return }
        draft = ""
        onSubmit?(text)
    }

    /// Clears the draft first, then closes the field.
    func escape() {
        if !draft.isEmpty { draft = "" } else { isTyping = false }
    }

    func answer(_ decision: ConsentDecision) {
        guard let request = consent else { return }
        consent = nil
        onConsent?(request, decision)
    }
}

/// Where the emblem rests along the top of the screen.
enum LiveDock: String, CaseIterable {
    case left, center, right

    static let inset: CGFloat = 70

    func midX(in area: CGRect) -> CGFloat {
        switch self {
        case .left: area.minX + Self.inset
        case .center: area.midX
        case .right: area.maxX - Self.inset
        }
    }

    static func nearest(to x: CGFloat, in area: CGRect) -> LiveDock {
        allCases.min { abs($0.midX(in: area) - x) < abs($1.midX(in: area) - x) }!
    }

    var alignment: Alignment {
        switch self {
        case .left: .topLeading
        case .center: .top
        case .right: .topTrailing
        }
    }

    /// The window for content of this size: below the menu bar and camera notch, growing inward from its dock.
    func frame(for size: CGSize, in area: CGRect) -> CGRect {
        let x: CGFloat = switch self {
        case .left: area.minX
        case .center: area.midX - size.width / 2
        case .right: area.maxX - size.width
        }
        return CGRect(x: x.rounded(), y: (area.maxY - size.height).rounded(), width: size.width, height: size.height)
    }
}

/// Never takes the keyboard unless the user is typing to Rot.
final class LivePanel: NSPanel {
    let model: LiveViewModel

    init(model: LiveViewModel) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 200, height: 130), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureAsLive(level: .notchPanel)
    }

    override var canBecomeKey: Bool { model.isTyping }
    override var canBecomeMain: Bool { false }

    private static func isReturn(_ event: NSEvent) -> Bool { event.keyCode == 36 || event.keyCode == 76 }

    override func cancelOperation(_ sender: Any?) { model.escape() }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            // Return never approves a card: only a click does.
            if model.consent != nil, Self.isReturn(event) { return }
            if event.keyCode == 53 { return model.escape() }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if model.consent != nil, Self.isReturn(event) { return true }
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
            // The app has no Edit menu, so editing keys are sent by hand.
            let edit: Selector? = switch event.charactersIgnoringModifiers?.lowercased() {
            case "x": #selector(NSText.cut(_:))
            case "c": #selector(NSText.copy(_:))
            case "v": #selector(NSText.paste(_:))
            case "a": #selector(NSText.selectAll(_:))
            case "z": Selector(("undo:"))
            default: nil
            }
            if let edit { return NSApp.sendAction(edit, to: nil, from: self) }
            if event.charactersIgnoringModifiers?.lowercased() == "d" {
                if model.consent == nil { model.isTyping.toggle() }
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

extension NSPanel {
    func configureAsLive(level: RotWindowLevel) {
        isFloatingPanel = true
        self.level = level.nsLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = RotWindowLevel.standardCollectionBehavior
        sharingType = .none
        animationBehavior = .none
    }
}

/// Buttons answer the first click even though the window is never in front.
final class LiveHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
public final class LivePanelController {
    let model: LiveViewModel
    let panel: LivePanel
    let notes = LiveNoteBoard()
    let cursor = LiveAgentCursor()
    public private(set) var isVisible = false
    /// Rot's own surfaces in AppKit global coordinates.
    public var onExclusionRectsChanged: (([CGRect]) -> Void)?
    public var sharingType: NSWindow.SharingType = .none {
        didSet {
            panel.sharingType = sharingType
            notes.sharingType = sharingType
            cursor.panel.sharingType = sharingType
        }
    }

    private let defaults: UserDefaults
    private var displayId: CGDirectDisplayID?
    private var contentSize = CGSize(width: 200, height: 130)
    private var shrink: Task<Void, Never>?
    private var drag: (mouse: NSPoint, origin: NSPoint)?
    private var previousApp: NSRunningApplication?
    private var subscriptions = Set<AnyCancellable>()
    private static let dockKey = "rot.live.dock"

    public convenience init(model: LiveViewModel) { self.init(model: model, defaults: .standard) }

    init(model: LiveViewModel, defaults: UserDefaults) {
        self.model = model
        self.defaults = defaults
        self.panel = LivePanel(model: model)
        model.dock = defaults.string(forKey: Self.dockKey).flatMap(LiveDock.init) ?? .center

        let root = LiveRootView(model: model, onSize: { [weak self] in self?.resize(to: $0) },
                                onDrag: { [weak self] in self?.dragged() }, onDrop: { [weak self] in self?.dropped() ?? false })
        let host = LiveHostingView(rootView: root)
        host.sizingOptions = []
        panel.contentView = host

        model.typingHook = { [weak self] in self?.typing($0) }
        notes.onChange = { [weak self] in self?.publishExclusions() }
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: panel)
            .sink { [weak self] _ in
                guard let self, self.model.draft.isEmpty else { return }
                self.model.isTyping = false
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.place() }
            .store(in: &subscriptions)
    }

    public func show(on screen: NSScreen?) {
        if let screen { displayId = screen.liveDisplayID }
        isVisible = true
        place()
        panel.rotOrderFront()
        publishExclusions()
    }

    public func hide() {
        model.isTyping = false
        isVisible = false
        panel.orderOut(nil)
        cursor.hide()
        publishExclusions()
    }

    public func addNote(id: String, text: String, at point: NormalizedPoint?, displayId: CGDirectDisplayID) {
        guard let screen = NSScreen.live(displayId) else { return }
        notes.add(id: id, text: text, at: point, on: screen, avoiding: isVisible ? [contentFrame] : [])
    }

    public func clearNotes() { notes.clear() }

    public func moveAgentCursor(to point: CGPoint, on displayId: CGDirectDisplayID, duration: Double) {
        cursor.move(to: point, duration: duration)
    }

    public func agentCursorPressed() { cursor.press() }
    public func hideAgentCursor() { cursor.hide() }

    // MARK: Geometry

    private var screen: NSScreen? { displayId.flatMap(NSScreen.live) ?? NSScreen.main ?? NSScreen.screens.first }

    /// The part of the screen under the menu bar and camera notch, even when the menu bar hides itself.
    private var area: CGRect? {
        guard let screen else { return nil }
        var area = screen.visibleFrame
        area.size.height = min(area.maxY, screen.frame.maxY - screen.safeAreaInsets.top) - area.minY
        return area
    }

    private var contentFrame: CGRect {
        guard let area else { return .zero }
        return model.dock.frame(for: contentSize, in: area).insetBy(dx: LiveMetrics.margin, dy: 0)
    }

    private func place() {
        guard let area else { return }
        panel.setFrame(model.dock.frame(for: contentSize, in: area), display: true)
    }

    /// Grows at once and shrinks late, so springs are never clipped.
    private func resize(to size: CGSize) {
        guard let area, size.width > 1, size != contentSize else { return }
        contentSize = size
        let target = model.dock.frame(for: size, in: area)
        let roomy = CGSize(width: max(size.width, panel.frame.width), height: max(size.height, panel.frame.height))
        panel.setFrame(model.dock.frame(for: roomy, in: area), display: true)
        shrink?.cancel()
        shrink = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self, self.drag == nil else { return }
            panel.setFrame(target, display: true)
        }
        publishExclusions()
    }

    private func dragged() {
        let mouse = NSEvent.mouseLocation
        let start = drag ?? (mouse, panel.frame.origin)
        drag = start
        guard hypot(mouse.x - start.mouse.x, mouse.y - start.mouse.y) >= 4 else { return }
        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
    }

    /// False when it was only a click.
    private func dropped() -> Bool {
        defer { drag = nil }
        guard let start = drag else { return false }
        let mouse = NSEvent.mouseLocation
        guard hypot(mouse.x - start.mouse.x, mouse.y - start.mouse.y) >= 4 else { return false }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) { displayId = screen.liveDisplayID }
        guard let area else { return true }
        let emblemX: CGFloat = switch model.dock {
        case .left: panel.frame.minX + LiveDock.inset
        case .center: panel.frame.midX
        case .right: panel.frame.maxX - LiveDock.inset
        }
        model.dock = .nearest(to: emblemX, in: area)
        defaults.set(model.dock.rawValue, forKey: Self.dockKey)
        glide(to: model.dock.frame(for: contentSize, in: area))
        publishExclusions()
        return true
    }

    private func glide(to frame: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return panel.setFrame(frame, display: true) }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            // A small overshoot reads as a spring.
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 1.25, 0.4, 1)
            panel.animator().setFrame(frame, display: true)
        }
    }

    private func typing(_ typing: Bool) {
        if typing {
            previousApp = NSWorkspace.shared.frontmostApplication
            isVisible = true
            place()
            panel.rotOrderFront(makeKey: true)
        } else if panel.isKeyWindow {
            // Ordering out and back is what hands the keyboard to the app underneath.
            panel.orderOut(nil)
            if isVisible { panel.rotOrderFront() }
            if NSApp.isActive { previousApp?.activate() }
        }
    }

    private func publishExclusions() {
        onExclusionRectsChanged?((isVisible ? [contentFrame] : []) + notes.frames)
    }
}

extension NSScreen {
    var liveDisplayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
    static func live(_ id: CGDirectDisplayID) -> NSScreen? { screens.first { $0.liveDisplayID == id } }
}
