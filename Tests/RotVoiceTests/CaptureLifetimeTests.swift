import RotCore
import RotVoice
import Foundation
import Testing

private actor HardwareProbe: AudioCapturing {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var isRunning = false
    private var startup: CheckedContinuation<Void, Never>?
    private var audio: AsyncStream<AudioChunk>.Continuation?
    private var levels: AsyncStream<Float>.Continuation?
    let scenario: String
    init(_ scenario: String) { self.scenario = scenario }
    func checkPermission() async -> MicDiagnostic { MicDiagnostic(status: .authorized, userMessage: "", settingsURL: nil) }
    func requestPermission() async -> MicDiagnostic { await checkPermission() }

    func startCapture(enableVoiceProcessing: Bool) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>) {
        starts += 1
        if scenario == "arming" && starts == 1 { await withCheckedContinuation { startup = $0 } }
        isRunning = true
        if scenario == "startupFailure" && starts == 1 { throw ProbeError.failed }
        let mic = AsyncStream<AudioChunk>.makeStream()
        let meter = AsyncStream<Float>.makeStream()
        audio = mic.continuation
        levels = meter.continuation
        return (mic.stream, meter.stream)
    }

    func releaseStartup() { startup?.resume(); startup = nil }
    func stopCapture() async {
        if isRunning { stops += 1 }
        isRunning = false
        audio?.finish()
        levels?.finish()
        audio = nil
        levels = nil
    }
}

private enum ProbeError: Error { case failed }

private struct FinishingSTT: STTEngine {
    let id = "fixture"
    let isLocal = true
    let scenario: String
    func checkAvailability(locale: Locale) async throws {
        if scenario == "unsupported" { throw ProbeError.failed }
    }
    func stream(audio: AsyncStream<AudioChunk>, locale: Locale, keyterms: [String]) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { cont in
            switch scenario {
            case "error": cont.finish(throwing: ProbeError.failed)
            case "cancelled": cont.finish(throwing: CancellationError())
            case "empty": cont.finish()
            case "literal":
                cont.yield(.final("scratch that"))
                cont.finish()
            case "early":
                cont.yield(.final("Where is Save"))
                cont.finish()
            default:
                let task = Task {
                    for await _ in audio {}
                    cont.finish()
                }
                cont.onTermination = { _ in task.cancel() }
            }
        }
    }
}

@Suite("Recording ownership", .timeLimit(.minutes(1)))
struct CaptureLifetimeTests {
    private func until(_ predicate: () async -> Bool) async -> Bool {
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < end {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await predicate()
    }

    @Test(arguments: ["startupFailure", "error", "empty", "early", "cancelled", "release", "cancel", "shutdown"])
    func terminalPaths(_ scenario: String) async throws {
        let hardware = HardwareProbe(scenario)
        let tap = InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false })
        let voice = VoiceCoordinator(audioCapture: hardware, sttEngine: FinishingSTT(scenario: scenario),
                                     ttsEngine: MockTTS(), interceptor: tap)
        do {
            try await voice.startListening(mode: .ask)
            #expect(scenario != "startupFailure")
        } catch { #expect(scenario == "startupFailure") }
        switch scenario {
        case "release": await voice.stopListening()
        case "cancel": await voice.cancel()
        case "shutdown": await voice.detachLifecycleHandlers()
        default: break
        }
        let terminal: VoiceState = switch scenario {
        case "startupFailure", "error", "cancelled": .error
        case "early": .thinking
        default: .idle
        }
        #expect(await until { await voice.state == terminal })
        #expect(await !hardware.isRunning)
        #expect(await hardware.stops == 1)
        #expect(await tap.currentModalState() == (terminal == .thinking ? .thinkingOrSpeaking : .none))
        await voice.cancel()
        try await voice.startListening(mode: .ask)
        #expect(await hardware.starts == 2)
        await voice.cancel()
        #expect(await hardware.stops == 2)
        #expect(await !hardware.isRunning)
    }

    @Test func releaseWhileDeviceStarts() async throws {
        let hardware = HardwareProbe("arming")
        let tap = InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false })
        let voice = VoiceCoordinator(audioCapture: hardware, sttEngine: FinishingSTT(scenario: "release"),
                                     ttsEngine: MockTTS(), interceptor: tap)
        let first = Task { try await voice.startListening(mode: .ask) }
        #expect(await until { await hardware.starts == 1 })
        #expect(await voice.state == .arming)
        let release = Task { await voice.stopListening() }
        #expect(await until { let state = await voice.state; return state != .arming && state != .listening })
        await hardware.releaseStartup()
        try await first.value
        await release.value
        #expect(await !hardware.isRunning)
        #expect(await hardware.stops == 1)
        #expect(await until { await voice.state == .idle })
        try await voice.startListening(mode: .ask)
        #expect(await hardware.isRunning)
        #expect(await voice.state == .listening)
        await voice.cancel()
    }
}

extension CaptureLifetimeTests {
    @Test func deviceLossAndStaleEvents() async throws {
        let hardware = HardwareProbe("release")
        let tap = InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false })
        let voice = VoiceCoordinator(audioCapture: hardware, sttEngine: FinishingSTT(scenario: "release"),
                                     ttsEngine: MockTTS(), interceptor: tap)
        try await voice.startListening(mode: .ask)
        await hardware.stopCapture()
        #expect(await until { await voice.state == .error })
        try await voice.startListening(mode: .ask)
        let error = AppError(code: .voiceFailed, userMessage: "Former recording")
        await voice.handleEvent(EventEnvelope(seq: 5, sessionId: "test", turnId: .new(), event: .turnError(error)))
        #expect(await voice.state == .listening)
        #expect(await hardware.isRunning)
        await voice.cancel()
        #expect(await hardware.stops == 2)
    }

    @Test func unavailableSTTDoesNotOpenHardware() async throws {
        let hardware = HardwareProbe("release")
        let voice = VoiceCoordinator(audioCapture: hardware, sttEngine: FinishingSTT(scenario: "unsupported"),
            ttsEngine: MockTTS(), interceptor: InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false }))
        await #expect(throws: ProbeError.self) { try await voice.startListening(mode: .ask) }
        #expect(await hardware.starts == 0)
        #expect(await voice.state == .error)
    }

    @Test func commandLikeDictationSurvivesVerbatim() async throws {
        let hardware = HardwareProbe("release")
        let result = AsyncStream<String>.makeStream()
        let voice = VoiceCoordinator(audioCapture: hardware, sttEngine: FinishingSTT(scenario: "literal"),
            ttsEngine: MockTTS(), interceptor: InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false }),
            onTranscriptSubmitted: { _, text, _ in result.continuation.yield(text); result.continuation.finish() })
        try await voice.startListening(mode: .dictate)
        var iterator = result.stream.makeAsyncIterator()
        #expect(await iterator.next() == "scratch that")
        #expect(await !hardware.isRunning)
    }
}
