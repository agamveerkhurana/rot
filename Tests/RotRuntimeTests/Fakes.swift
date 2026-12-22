import RotBrain
import RotContext
import RotCore
import RotDrive
import RotPlatform
@testable import RotRuntime
import RotUI
@testable import RotVision
import RotVoice
import CoreGraphics
import Foundation
import os

/// Replies from a script and records everything it was sent.
final class ScriptedClient: BrainProviderClient {
    typealias Reply = @Sendable (BrainProviderRequest) throws -> [BrainStreamChunk]
    let provider: ProviderKind
    let defaultCoordFormat: CoordFormat
    private let reply: Reply
    private let log = OSAllocatedUnfairLock(initialState: [BrainProviderRequest]())

    init(_ provider: ProviderKind, format: CoordFormat = .xy01, reply: @escaping Reply) {
        self.provider = provider
        defaultCoordFormat = format
        self.reply = reply
    }

    var requests: [BrainProviderRequest] { log.withLock { $0 } }

    func stream(_ request: BrainProviderRequest, apiKey: String?) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        log.withLock { $0.append(request) }
        return AsyncThrowingStream { continuation in
            do {
                try reply(request).forEach { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}

func call(_ name: String, _ json: String) -> BrainStreamChunk {
    .toolCall(.make(callId: UUID().uuidString, name: name, argumentsJSON: json))
}

extension BrainProviderRequest {
    func offers(_ tool: String) -> Bool { tools.contains { $0.name == tool } }
    var text: String { messages.map(\.text).joined(separator: "\n") }
    var hasImage: Bool { messages.contains { $0.imageData != nil } }
}

func jpeg(width: Int, height: Int) -> Data {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    return ImageEncoding.encodeJPEG(context.makeImage()!)!
}

actor FakeVision: GroundingVision {
    /// A Retina capture that was sent to the model at half size.
    static let frame = CapturedFrame(
        envelope: CaptureEnvelope(
            displayId: CGMainDisplayID(), logicalFrameCG: CGRect(x: 0, y: 0, width: 1000, height: 500),
            capturePixels: PixelSize(width: 2000, height: 1000)!, backingScaleFactor: 2, windowId: 42, bundleId: "com.example.app"
        ),
        jpegData: jpeg(width: 1000, height: 500), ocrSummary: "SCREEN-OCR"
    )

    private(set) var captures = 0
    let candidates: [GroundCandidate]
    let error: AppError?

    init(candidates: [GroundCandidate] = [], error: AppError? = nil) {
        self.candidates = candidates
        self.error = error
    }

    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame {
        captures += 1
        if let error { throw error }
        return Self.frame
    }

    func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate] { [] }

    func prepareGroundingBundle(query: String, for frame: CapturedFrame) async -> GroundingBundle? {
        GroundingBundle(
            envelope: frame.envelope, providerImageData: frame.jpegData, providerImageSize: PixelSize(width: 1000, height: 500)!,
            preset: .gemini, candidates: candidates, somLookup: [:], somImageData: nil, fastPathMatch: nil,
            compactPromptIndex: candidates.map(\.label).joined(separator: "\n"), occludedByUI: false
        )
    }

    func zoomCrop(for frame: CapturedFrame, around rect: NormalizedRect, reasons: [ZoomTriggerReason]) async -> Pass2ROIPayload? { nil }
    static let window = WindowMetadata(windowId: 42, ownerPid: 9, bundleId: "com.example.app", layer: 0,
                                       frameCG: CGRect(x: 0, y: 0, width: 1000, height: 500))
    nonisolated func makeTracker() -> AnchorTracker {
        AnchorTracker(windowFrameQuery: { _ in FakeVision.window })
    }
    private var track = false
    private var pause: CheckedContinuation<Void, Never>?
    private(set) var trackingReads = 0
    private(set) var trackingReturns = 0
    func enableTracking() { track = true }
    func releaseTracker() { pause?.resume(); pause = nil }
    func keyframe(for displayId: CGDirectDisplayID) async -> MasterCaptureRecord? {
        guard track else { return nil }
        let context = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return MasterCaptureRecord(envelope: Self.frame.envelope, image: context.makeImage()!, signature: nil,
                                   redacted: false, windowMetadata: Self.window, frameUnchanged: false)
    }
    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode, origin: AmbientOrigin?) async throws -> CapturedFrame {
        try await capture(displayId: displayId, mode: mode)
    }
    func isCurrent(_ frame: CaptureEnvelope, origin: AmbientOrigin) -> Bool { frame.bundleId == origin.bundleId }
    func trackingFrame(for frame: CaptureEnvelope) async throws -> MasterCaptureRecord {
        trackingReads += 1
        await withCheckedContinuation { pause = $0 }
        trackingReturns += 1
        return await keyframe(for: frame.displayId)!
    }
    private(set) var forgetCount = 0
    func forgetFrames() async { forgetCount += 1 }
    func warmUp() async {}
}

struct FakeAmbient: AmbientContextProviding {
    func snapshot(includeClipboard: Bool) async -> AmbientSnapshot {
        AmbientSnapshot(appName: "Example", bundleId: "com.example.app", windowTitle: "SECRET-WINDOW", selectedText: "SELECTED-TEXT")
    }
}

actor SilentMicrophone: AudioCapturing {
    var isRunning: Bool { false }
    func checkPermission() async -> MicDiagnostic { MicDiagnostic(status: .denied, userMessage: "No microphone", settingsURL: nil) }
    func requestPermission() async -> MicDiagnostic { await checkPermission() }
    func startCapture(enableVoiceProcessing: Bool) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>) {
        throw AppError(code: .permissionDenied, userMessage: "No microphone")
    }
    func stopCapture() async {}
}

final class RecordingSpeaker: TTSEngine {
    let id = "fake", isLocal = true
    private let log = OSAllocatedUnfairLock(initialState: [String]())
    var spoken: [String] { log.withLock { $0 } }
    func speak(text: String, preset: VoicePreset, speed: Double, languageCode: String?, onWordCue: (@Sendable (SpeechCue) -> Void)?) async throws {
        log.withLock { $0.append(text) }
    }
    func stopImmediate() {}
}

final class MemorySettingsStore: SettingsStoring {
    private let box: OSAllocatedUnfairLock<SettingsSnapshot?>
    init(_ snapshot: SettingsSnapshot?) { box = OSAllocatedUnfairLock(initialState: snapshot) }
    func load() -> SettingsSnapshot? { box.withLock { $0 } }
    func save(_ snapshot: SettingsSnapshot) { box.withLock { $0 = snapshot } }
}

actor RecordingSink: EventSink {
    nonisolated let sessionTag: Int64 = 4242
    private(set) var actions: [String] = []
    var currentMouseLocation: CGPoint { .zero }
    var isSecureInputEnabled: Bool { false }
    func displayBounds(for displayId: CGDirectDisplayID) async -> (bounds: CGRect, scale: Double)? { (CGRect(x: 0, y: 0, width: 1000, height: 500), 2) }
    func moveCursor(to point: CGPoint, displayId: CGDirectDisplayID, glideSteps: Int, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool, onFrame: (@Sendable (CursorGlideSample) -> Void)?) async throws {}
    func click(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int, holdMs: Int) async throws { actions.append("click \(Int(point.x.rounded())),\(Int(point.y.rounded()))") }
    func drag(from start: CGPoint, to end: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool) async throws { actions.append("drag") }
    func scroll(at point: CGPoint?, displayId: CGDirectDisplayID, dx: Double, dy: Double, unit: DriveScrollUnit, ticks: Int, isCancelled: @escaping @Sendable () -> Bool) async throws { actions.append("scroll") }
    func typeText(_ text: String, preferClipboard: Bool, isCancelled: @escaping @Sendable () -> Bool) async throws { actions.append("type \(text)") }
    func pressHotkey(key: String, modifiers: [String]) async throws { actions.append("key \(key)") }
    func releaseAllInputs() async {}
}

struct FakeAX: AXActionProviding {
    func frontmostWindow() async -> FrontmostWindowInfo? {
        FrontmostWindowInfo(pid: 1, bundleId: "com.example.app", appName: "Example", windowTitle: "Window")
    }
    func clickPoint(_ point: CGPoint, ref: String?) async -> Result<CGPoint, AppError> { .success(point) }
    func enableManualAccessibility(pid: pid_t, bundleId: String?) async {}
    func snapshotElements(displayId: CGDirectDisplayID, displayBoundsCG: CGRect, maxNodes: Int) async -> [RotDrive.AXElementSnapshot] { [] }
    func pressElement(ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> { .success(()) }
    func setElementValue(_ text: String, ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> { .success(()) }
    func pressMenuPath(_ path: [String], pid: pid_t?) async -> Result<Void, AppError> { .success(()) }
}

struct FakeApps: AppActionProviding {
    func openApp(bundleId: String) async throws {}
    func openURL(_ url: URL) async throws {}
    func runShortcut(name: String, allowlist: Set<String>) async throws -> String { "" }
}

/// A complete runtime with no windows, network, microphone, screen or real input.
@MainActor
final class Harness {
    let runtime: RotRuntime
    let vision: FakeVision
    let speaker = RecordingSpeaker()
    let sink = RecordingSink()
    let secrets: InMemorySecretStore
    let store: MemorySettingsStore
    private(set) var events: [RotEvent] = []
    private var listener: Task<Void, Never>?
    private let root: URL

    var notch: NotchViewModel { runtime.ui.notch.viewModel }

    init(
        _ clients: [any BrainProviderClient],
        keys: [String: String] = ["api.gemini": "test-key", "api.anthropic": "test-key", "api.openai": "test-key"],
        vision: FakeVision = FakeVision(),
        ambient: any AmbientContextProviding = FakeAmbient(),
        startTap: Bool = true,
        clis: [String] = [],
        canSeeScreen: Bool = true,
        consent: ConsentBroker = ConsentBroker(),
        live: (any LiveModelStreaming)? = nil,
        axLayer: any AXActionProviding = FakeAX(),
        paper: PaperWindow? = nil,
        builder: (any ModelBuilding)? = nil,
        tts: (any TTSEngine)? = nil,
        hears: Bool = false,
        settings change: (inout SettingsSnapshot) -> Void = { $0.privacyMode = .cloudFast }
    ) async throws {
        RotWindowPolicy.isHeadless = true
        var settings = SettingsSnapshot()
        settings.onboardingComplete = true
        change(&settings)
        self.vision = vision
        secrets = InMemorySecretStore(seed: keys)
        store = MemorySettingsStore(settings)
        let paths = StoragePaths.testRoot()
        root = paths.rootDirectory.deletingLastPathComponent()
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sink: any EventSink = paper ?? sink, axLayer: any AXActionProviding = paper ?? axLayer
        let sight: any GroundingVision = paper ?? vision
        runtime = try RotRuntime(RuntimeDependencies(
            paths: paths, secretStore: secrets, settings: store,
            brainClients: Dictionary(uniqueKeysWithValues: clients.map { ($0.provider, $0) }),
            liveModel: live.map { model in { @Sendable () -> any LiveModelStreaming in model } },
            modelBuilder: builder.map { builder in { @Sendable () -> any ModelBuilding in builder } },
            vision: { _ in sight }, audio: hears ? QuietMicrophone() : SilentMicrophone(), stt: hears ? DeafRecogniser() : AppleNativeSTTEngine(), tts: tts ?? speaker, ambient: ambient,
            drive: DriveHardware(makeSink: { sink }, appLayer: FakeApps(), axLayer: axLayer),
            skillDirectories: [repo.appendingPathComponent("Skills")],
            installedCLIs: { clis }, canCaptureScreen: { canSeeScreen }, canControlMac: { true }, startInputTap: { _ in startTap }
        ), consent: consent)
        await runtime.start()
        let stream = await runtime.bus.subscribe(sessionId: nil)
        listener = Task { [weak self] in
            for await envelope in stream { self?.events.append(envelope.event) }
        }
        // Subscriptions start on their own tasks.
        _ = await until { await self.runtime.bus.stats().subscriberCount >= 2 }
    }

    func close() async {
        listener?.cancel()
        await runtime.shutDown()
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func until(_ seconds: Double = 5, _ done: @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await done()
    }

    var finalText: String? {
        events.reversed().lazy.compactMap { if case .turnEnd(let end) = $0 { end.finalText } else { nil } }.first
    }
    var error: AppError? {
        events.reversed().lazy.compactMap { if case .turnError(let error) = $0 { error } else { nil } }.first
    }
    var marks: [DrawMark] { events.compactMap { if case .drawMark(let mark) = $0 { mark } else { nil } } }

    func askAndFinish(_ prompt: String) async {
        let before = events.count
        runtime.ask(prompt)
        await until {
            self.events.dropFirst(before).contains {
                switch $0 { case .turnEnd, .turnError: true; default: false }
            }
        }
    }
}

final class PausedAnswer: BrainProviderClient {
    let provider = ProviderKind.gemini, defaultCoordFormat = CoordFormat.xy01
    let streamPair = AsyncThrowingStream<BrainStreamChunk, Error>.makeStream()
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    func stream(_ request: BrainProviderRequest, apiKey: String?) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        if requests.withLock({ $0.append(request.text); return $0.count == 1 }) {
            streamPair.continuation.yield(.textDelta("PartialMarker"))
            return streamPair.stream
        }
        return AsyncThrowingStream { $0.yield(.textDelta("clean")); $0.finish() }
    }
}

/// Plays one scripted reply per turn. A reply whose last command is nil stays open until it is interrupted.
actor ScriptedLiveModel: LiveModelStreaming {
    private var replies: [[LiveCommand?]]
    private(set) var turns: [LiveModelTurn] = []
    private(set) var interrupts = 0
    private(set) var ended = false
    private var open: AsyncThrowingStream<LiveCommand, any Error>.Continuation?

    init(_ replies: [[LiveCommand?]]) { self.replies = replies }

    func warmUp() async {}
    func send(_ turn: LiveModelTurn) async -> AsyncThrowingStream<LiveCommand, any Error> {
        open?.finish()
        turns.append(turn)
        let (stream, output) = AsyncThrowingStream<LiveCommand, any Error>.makeStream()
        let reply = replies.isEmpty ? [.done] : replies.removeFirst()
        for command in reply { if let command { output.yield(command) } }
        if reply.last == .some(nil) { open = output } else { output.finish() }
        return stream
    }
    func interrupt() async { interrupts += 1; open?.finish(); open = nil }
    func end() async { ended = true }
}

/// A microphone in a silent room.
actor QuietMicrophone: AudioCapturing {
    private var open: AsyncStream<AudioChunk>.Continuation?
    var isRunning: Bool { open != nil }
    func checkPermission() async -> MicDiagnostic { MicDiagnostic(status: .authorized, userMessage: "", settingsURL: nil) }
    func requestPermission() async -> MicDiagnostic { await checkPermission() }
    func startCapture(enableVoiceProcessing: Bool) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>) {
        let (stream, input) = AsyncStream<AudioChunk>.makeStream()
        open = input
        return (stream, AsyncStream { $0.finish() })
    }
    func stopCapture() async { open?.finish(); open = nil }
}

struct DeafRecogniser: STTEngine {
    let id = "deaf", isLocal = true
    func checkAvailability(locale: Locale) async throws {}
    func stream(audio: AsyncStream<AudioChunk>, locale: Locale, keyterms: [String]) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { output in Task { for await _ in audio {}; output.finish() } }
    }
}

/// Keeps talking until it is stopped.
final class TalkativeSpeaker: TTSEngine {
    let id = "talkative", isLocal = true
    private struct State { var spoken: [String] = [], stops = 0, talk: CheckedContinuation<Void, Never>? }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    var spoken: [String] { state.withLock { $0.spoken } }
    var stops: Int { state.withLock { $0.stops } }
    func speak(text: String, preset: VoicePreset, speed: Double, languageCode: String?, onWordCue: (@Sendable (SpeechCue) -> Void)?) async throws {
        onWordCue?(SpeechCue(stepIndex: 0, wordOffset: 1, action: "word"))
        await withCheckedContinuation { talk in state.withLockUnchecked { $0.spoken.append(text); $0.talk = talk } }
    }
    func finishLine() { stopImmediate() }
    func stopImmediate() {
        let talk = state.withLockUnchecked { state in state.stops += 1; defer { state.talk = nil }; return state.talk }
        talk?.resume()
    }
}

/// Plays one scripted object per request. A script whose last line is nil stays open until it is interrupted.
actor ScriptedBuilder: ModelBuilding {
    private var scripts: [[ModelCommand?]]
    private(set) var requests: [(text: String, hadPicture: Bool)] = []
    private(set) var interrupts = 0
    private(set) var ended = false
    private var open: AsyncThrowingStream<ModelCommand, any Error>.Continuation?

    init(_ scripts: [[ModelCommand?]]) { self.scripts = scripts }

    func warmUp() async {}
    func build(_ request: String, jpeg: Data?) async -> AsyncThrowingStream<ModelCommand, any Error> {
        open?.finish()
        requests.append((request, jpeg != nil))
        let (stream, output) = AsyncThrowingStream<ModelCommand, any Error>.makeStream()
        let script = scripts.isEmpty ? [.done] : scripts.removeFirst()
        for command in script { if let command { output.yield(command) } }
        if script.last == .some(nil) { open = output } else { output.finish() }
        return stream
    }
    func interrupt() async { interrupts += 1; open?.finish(); open = nil }
    func end() async { ended = true }
}
