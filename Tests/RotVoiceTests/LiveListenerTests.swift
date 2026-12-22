import AVFoundation
import RotCore
import RotVoice
import Foundation
import Testing

private let vocabulary = ["what", "is", "on", "my", "screen", "open", "settings", "and", "turn", "dark", "mode", "thanks"]

/// A microphone whose "speech" is a level that names a word.
private actor FakeMic: AudioCapturing {
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    private(set) var starts = 0
    var isRunning: Bool { continuation != nil }
    var failuresLeft = 0
    func checkPermission() async -> MicDiagnostic { MicDiagnostic(status: .authorized, userMessage: "", settingsURL: nil) }
    func requestPermission() async -> MicDiagnostic { await checkPermission() }
    func startCapture(enableVoiceProcessing: Bool) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>) {
        if failuresLeft > 0 { failuresLeft -= 1; throw AppError(code: .voiceFailed, userMessage: "no device") }
        starts += 1
        let audio = AsyncStream<AudioChunk>.makeStream()
        continuation = audio.continuation
        return (audio.stream, AsyncStream { $0.finish() })
    }
    func stopCapture() async { continuation?.finish(); continuation = nil }
    func fail(times: Int) { failuresLeft = times }
    func changeRoute() async { await stopCapture() }

    func play(_ amplitude: Float, seconds: Double) {
        for _ in 0..<Int((seconds / 0.02).rounded()) {
            continuation?.yield(AudioChunk(samples: [Float](repeating: amplitude, count: 320), rms: amplitude))
        }
    }
    func say(_ words: String, noise: Float = 0.001) {
        for word in words.split(separator: " ") {
            play(0.1 + Float(vocabulary.firstIndex(of: String(word))!) * 0.01, seconds: 0.3)
            play(noise, seconds: 0.06)
        }
    }
    func quiet(_ seconds: Double, noise: Float = 0.001) { play(noise, seconds: seconds) }
}

private final class FakeSTT: STTEngine, @unchecked Sendable {
    let id = "fake"
    let isLocal = true
    private let lock = NSLock()
    private var failures: Int
    private var opened = 0
    var streams: Int { lock.withLock { opened } }
    init(failures: Int = 0) { self.failures = failures }

    func stream(audio: AsyncStream<AudioChunk>, locale: Locale, keyterms: [String]) -> AsyncThrowingStream<TranscriptEvent, Error> {
        let fails = lock.withLock { opened += 1; failures -= 1; return failures >= 0 }
        return AsyncThrowingStream { cont in
            Task {
                var words: [String] = []
                var last = -1
                for await chunk in audio {
                    let index = chunk.rms > 0.09 ? Int(((chunk.rms - 0.1) * 100).rounded()) : -1
                    if index >= 0 && index != last {
                        if fails { return cont.finish(throwing: AppError(code: .voiceFailed, userMessage: "recogniser died")) }
                        words.append(vocabulary[index])
                        cont.yield(.partial(words.joined(separator: " ")))
                    }
                    last = index
                }
                if !words.isEmpty { cont.yield(.final(words.joined(separator: " "))) }
                cont.finish()
            }
        }
    }
}

/// Reads events one at a time without hanging a test.
private actor Inbox {
    private var events: [LiveSpeechEvent] = []
    private(set) var utterances: [String] = []
    private var read = 0
    func add(_ event: LiveSpeechEvent) {
        events.append(event)
        if case .utterance(let text) = event { utterances.append(text) }
    }
    nonisolated func collect(_ stream: AsyncStream<LiveSpeechEvent>) {
        Task { for await event in stream { await self.add(event) } }
    }
    func wait(_ matches: (LiveSpeechEvent) -> Bool) async -> Bool {
        for _ in 0..<600 {
            while read < events.count {
                read += 1
                if matches(events[read - 1]) { return true }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
    func utterance() async -> String? {
        var found: String?
        _ = await wait { if case .utterance(let text) = $0 { found = text; return true }; return false }
        return found
    }
    func partial(_ text: String) async -> Bool { await wait { $0 == .partial(text) } }
    func settle() async { try? await Task.sleep(for: .milliseconds(150)) }
}

@Suite("LiveListener")
struct LiveListenerTests {
    private func listening(_ stt: FakeSTT = FakeSTT()) async throws -> (FakeMic, LiveListener, Inbox) {
        let mic = FakeMic()
        let listener = LiveListener(audio: mic, stt: stt)
        let inbox = Inbox()
        inbox.collect(try await listener.start())
        await mic.quiet(1)
        return (mic, listener, inbox)
    }

    @Test func severalUtterancesArriveOnceEach() async throws {
        let (mic, listener, inbox) = try await listening()
        for sentence in ["what is on my screen", "open settings", "thanks"] {
            await mic.say(sentence)
            await mic.quiet(1)
            #expect(await inbox.utterance() == sentence)
        }
        await mic.quiet(5)
        await inbox.settle()
        #expect(await inbox.utterances.count == 3)
        #expect(await mic.starts == 1)
        await listener.stop()
    }

    @Test func whatIsSaidWhileIgnoringIsGone() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.say("what is")
        #expect(await inbox.partial("what is"))
        await listener.setIgnoring(true)
        #expect(await inbox.partial(""))
        await mic.say("open settings")
        await mic.quiet(1.5)
        await inbox.settle()
        #expect(await inbox.utterances.isEmpty)
        await listener.setIgnoring(false)
        await mic.say("dark mode")
        await mic.quiet(1)
        #expect(await inbox.utterance() == "dark mode")
        #expect(await mic.starts == 1)
        await listener.stop()
    }

    @Test func aShortGapDoesNotSplit() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.say("open")
        await mic.quiet(0.5)   // past the point where the stream is closed, short of the pause
        #expect(await inbox.partial("open"))
        await mic.say("settings")
        await mic.quiet(1)
        #expect(await inbox.utterance() == "open settings")
        await listener.stop()
    }

    @Test func aMidThoughtPauseContinues() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.say("open settings and")
        await mic.quiet(0.9)
        await inbox.settle()
        #expect(await inbox.utterances.isEmpty)
        await mic.say("turn on dark mode")
        await mic.quiet(1)
        #expect(await inbox.utterance() == "open settings and turn on dark mode")
        await listener.stop()
    }

    @Test func steadyRoomNoiseIsSilence() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.quiet(6, noise: 0.02)
        await mic.say("open settings", noise: 0.02)
        await mic.quiet(1, noise: 0.02)
        #expect(await inbox.utterance() == "open settings")
        await listener.stop()
    }

    @Test func flushSendsImmediately() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.say("what is on")
        #expect(await inbox.partial("what is on"))
        await listener.flush()
        #expect(await inbox.utterance() == "what is on")
        await mic.quiet(2)
        await inbox.settle()
        #expect(await inbox.utterances.count == 1)
        await listener.stop()
    }

    @Test func muteClosesTheMicrophoneAndUnmuteReopens() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.say("open")
        #expect(await inbox.partial("open"))
        await listener.setMuted(true)
        #expect(await mic.isRunning == false)
        #expect(await inbox.utterance() == "open")
        await listener.setMuted(false)
        #expect(await mic.isRunning)
        await mic.quiet(0.5)
        await mic.say("settings")
        await mic.quiet(1)
        #expect(await inbox.utterance() == "settings")
        await listener.stop()
        #expect(await mic.isRunning == false)
    }

    @Test func aRouteChangeKeepsTheSentence() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.say("open")
        #expect(await inbox.partial("open"))
        await mic.fail(times: 1)
        await mic.changeRoute()
        for _ in 0..<400 where await mic.starts < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await mic.starts == 2)
        await mic.say("settings")
        await mic.quiet(1)
        #expect(await inbox.utterance() == "open settings")
        await listener.stop()
    }

    @Test func aDeadMicrophoneReportsFailure() async throws {
        let (mic, listener, inbox) = try await listening()
        await mic.fail(times: 100)
        await mic.changeRoute()
        #expect(await inbox.wait { if case .failed = $0 { true } else { false } })
        await listener.stop()
    }

    @Test func aRecogniserErrorLosesNoAudio() async throws {
        let (mic, listener, inbox) = try await listening(FakeSTT(failures: 1))
        await mic.say("open settings")
        await mic.quiet(1)
        #expect(await inbox.utterance() == "open settings")
        await listener.stop()
    }

    @Test func aRecogniserThatKeepsFailingStops() async throws {
        let (mic, listener, inbox) = try await listening(FakeSTT(failures: 100))
        await mic.say("open")
        #expect(await inbox.wait { $0 == .failed("recogniser died") })
        await listener.stop()
    }

    @Test func anHourOfSessionStaysSmallAndAccurate() async throws {
        let stt = FakeSTT()
        let (mic, listener, inbox) = try await listening(stt)
        for round in 0..<60 {
            await mic.quiet(55)
            await mic.say("open settings")
            await mic.quiet(1)
            #expect(await inbox.utterance() == "open settings", "round \(round)")
        }
        #expect(await inbox.utterances.count == 60)
        // Idle audio rotates streams, so none ever holds more than half a minute.
        #expect(stt.streams > 100)
        await listener.stop()
    }
}

@Suite("Listening hotkeys")
struct ListeningHotkeyTests {
    private func flags(_ modifiers: ModifierSet, _ time: Double) -> RawInputEvent {
        RawInputEvent(kind: .flagsChanged, keyCode: 58, modifiers: modifiers, timestampSeconds: time)
    }
    private func tap(_ detector: inout HotkeyDetector, at time: Double) -> [HotkeyEvent] {
        detector.consume(flags([.control, .option], time)) + detector.consume(flags([], time + 0.05))
    }

    @Test func aQuickTapTogglesAndADoubleTapTogglesOnce() {
        var detector = HotkeyDetector()
        #expect(tap(&detector, at: 1) == [.askArming, .askArmCancelled, .askTapped])
        #expect(tap(&detector, at: 1.15) == [.askArming, .askArmCancelled])
        #expect(tap(&detector, at: 2).last == .askTapped)
    }

    @Test func holdingOrAddingKeysIsNotATap() {
        var detector = HotkeyDetector()
        let held = detector.consume(flags([.control, .option], 1)) + detector.consume(flags([], 1.5))
        #expect(held == [.askArming, .askPressed, .askReleased])
        let extra = detector.consume(flags([.control, .option], 2)) + detector.consume(flags([.control, .option, .shift], 2.02))
            + detector.consume(flags([], 2.05))
        #expect(extra == [.askArming, .askArmCancelled])
    }

    @Test func controlSpaceIsSwallowedAndToggles() {
        var detector = HotkeyDetector(profile: .controlSpace)
        let down = InputInterceptor.evaluateEvent(
            RawInputEvent(kind: .keyDown, keyCode: 49, modifiers: [.control], timestampSeconds: 1),
            modalState: .none, driveOrigin: nil, detector: &detector, swallowAllowed: true)
        #expect(down.swallowEvent && down.hotkeyEvents == [.askArming])
        #expect(detector.consume(RawInputEvent(kind: .keyUp, keyCode: 49, modifiers: [.control], timestampSeconds: 1.05)) == [.askArmCancelled, .askTapped])
        #expect(InputInterceptor.preferredTapMode(modalState: .none, profile: .controlSpace, axTrusted: true, listenGranted: true) == .defaultTap)
    }

    @Test func doubleEscapeIsReportedWithoutSwallowingMore() {
        for state in [InterceptorModalState.none, .voiceOrDictation, .drive] {
            var detector = HotkeyDetector()
            func key(_ kind: InterceptorKeyEventKind, _ time: Double) -> InterceptorDecision {
                InputInterceptor.evaluateEvent(RawInputEvent(kind: kind, keyCode: 53, timestampSeconds: time),
                    modalState: state, driveOrigin: nil, detector: &detector, swallowAllowed: true)
            }
            let first = key(.keyDown, 1)
            _ = key(.keyUp, 1.05)
            let second = key(.keyDown, 1.5)
            #expect(!first.hotkeyEvents.contains(.escapeDoublePressed))
            #expect(second.hotkeyEvents.contains(.escapeDoublePressed))
            #expect(second.swallowEvent == (state != .none))
            _ = key(.keyUp, 1.55)
            #expect(!key(.keyDown, 4).hotkeyEvents.contains(.escapeDoublePressed))
            _ = key(.keyUp, 4.05)
        }
        // Holding the key down is one press.
        var detector = HotkeyDetector()
        let repeats = (0..<5).flatMap { detector.consume(RawInputEvent(kind: .keyDown, keyCode: 53, timestampSeconds: Double($0) * 0.1)) }
        #expect(!repeats.contains(.escapeDoublePressed))
    }
}

/// Opt-in: the real on-device recogniser on synthesised speech, at real-time speed, with no microphone.
/// ROT_LIVE_STT=1
private actor FileMic: AudioCapturing {
    private let samples: [Float]
    private var task: Task<Void, Never>?
    private(set) var isRunning = false
    private(set) var startedAt = ContinuousClock.now
    init(_ samples: [Float]) { self.samples = samples }
    func checkPermission() async -> MicDiagnostic { MicDiagnostic(status: .authorized, userMessage: "", settingsURL: nil) }
    func requestPermission() async -> MicDiagnostic { await checkPermission() }
    func startCapture(enableVoiceProcessing: Bool) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>) {
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        isRunning = true
        startedAt = .now
        let samples = samples, start = startedAt
        task = Task {
            var i = 0
            while i < samples.count, !Task.isCancelled {
                let part = Array(samples[i..<min(i + 320, samples.count)])
                i += 320
                try? await Task.sleep(until: start + .seconds(Double(i) / 16_000), clock: .continuous)
                continuation.yield(AudioChunk(samples: part))
            }
        }
        return (stream, AsyncStream { $0.finish() })
    }
    func stopCapture() async { task?.cancel(); isRunning = false }
}

@Suite("LiveListener with the real recogniser", .enabled(if: ProcessInfo.processInfo.environment["ROT_LIVE_STT"] == "1"))
struct LiveRecogniserTests {
    private func synthesize(_ text: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, "--data-format=LEF32@16000", text]
        try say.run()
        say.waitUntilExit()
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    @Test func delayAndTranscripts() async throws {
        let sentences = [
            "What is on my screen right now?",
            "Please open the settings window and [[slnc 800]] turn on dark mode.",
            "Thank you, that is all I need.",
            "Can you find the email from Sarah about the budget?",
            "Scroll down a little bit.",
        ]
        var samples = [Float](repeating: 0, count: 8_000)
        var ends: [Double] = []
        for (index, sentence) in sentences.enumerated() {
            let speech = try synthesize(sentence)
            let last = speech.lastIndex { abs($0) > 0.01 } ?? speech.count - 1
            ends.append(Double(samples.count + last) / 16_000)
            samples += speech[...last]
            samples += [Float](repeating: 0, count: index % 2 == 0 ? 24_000 : 32_000)
        }
        samples += [Float](repeating: 0, count: 32_000)

        let mic = FileMic(samples)
        // ROT_MODELS=<Models folder> listens with the downloaded transcriber.
        let models = ProcessInfo.processInfo.environment["ROT_MODELS"].map { URL(fileURLWithPath: $0).appendingPathComponent("parakeet-redux") }
        let stt: any STTEngine = models.flatMap(ParakeetSTTEngine.init) ?? AppleNativeSTTEngine()
        let listener = LiveListener(audio: mic, stt: stt)
        let events = try await listener.start()
        let start = await mic.startedAt
        let timeout = Task {
            try await Task.sleep(for: .seconds(Double(samples.count) / 16_000 + 3))
            await listener.stop()
        }
        var heard: [(String, Double)] = []
        for await event in events {
            if case .utterance(let text) = event { heard.append((text, (ContinuousClock.now - start) / .seconds(1))) }
            if case .failed(let message) = event { Issue.record("\(message)") }
        }
        timeout.cancel()
        for (index, item) in heard.enumerated() {
            let end = ends.last { $0 < item.1 } ?? 0
            print(String(format: "STT utterance %d: %.2f s after speech ended: ", index, item.1 - end) + item.0)
        }
        #expect(heard.count == sentences.count)
    }
}
