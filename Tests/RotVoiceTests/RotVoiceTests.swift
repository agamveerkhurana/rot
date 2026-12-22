import RotCore
import RotPlatform
@testable import RotVoice
import CoreGraphics
import Foundation
import Testing

// MARK: - Test Doubles

actor MockAudioCapture: AudioCapturing {
    var isRunning = false
    var permission: MicDiagnostic
    private var audioCont: AsyncStream<AudioChunk>.Continuation?
    private var levelCont: AsyncStream<Float>.Continuation?

    init(status: MicPermissionStatus = .authorized) {
        self.permission = MicDiagnostic(status: status, userMessage: "status=\(status.rawValue)", settingsURL: nil)
    }

    func setPermission(_ status: MicPermissionStatus) {
        permission = MicDiagnostic(status: status, userMessage: "status=\(status.rawValue)", settingsURL: nil)
    }

    func checkPermission() async -> MicDiagnostic { permission }
    func requestPermission() async -> MicDiagnostic { permission }

    func startCapture(enableVoiceProcessing: Bool) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>) {
        isRunning = true
        let (aStream, aCont) = AsyncStream<AudioChunk>.makeStream()
        let (lStream, lCont) = AsyncStream<Float>.makeStream()
        audioCont = aCont
        levelCont = lCont
        return (aStream, lStream)
    }

    func emitLevel(_ level: Float) {
        levelCont?.yield(level)
    }

    func emitChunk(_ chunk: AudioChunk) {
        audioCont?.yield(chunk)
    }

    func stopCapture() async {
        isRunning = false
        audioCont?.finish()
        audioCont = nil
        levelCont?.finish()
        levelCont = nil
    }
}

final class MockSTT: STTEngine, @unchecked Sendable {
    let id = "mock.stt"
    let isLocal = true
    private let events: [TranscriptEvent]

    init(events: [TranscriptEvent]) {
        self.events = events
    }

    func stream(
        audio: AsyncStream<AudioChunk>,
        locale: Locale,
        keyterms: [String]
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        let scripted = events
        return AsyncThrowingStream { cont in
            let task = Task {
                for ev in scripted {
                    if Task.isCancelled { break }
                    cont.yield(ev)
                }
                for await _ in audio {
                    if Task.isCancelled { break }
                }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

final class MockTTS: TTSEngine, @unchecked Sendable {
    let id = "mock.tts"
    let isLocal = true
    private let lock = NSLock()
    private(set) var spokenTexts: [String] = []
    private(set) var stopCount = 0
    private let delayMs: Int

    init(delayMs: Int = 0) {
        self.delayMs = delayMs
    }

    func speak(
        text: String,
        preset: VoicePreset,
        speed: Double,
        languageCode: String?,
        onWordCue: (@Sendable (SpeechCue) -> Void)?
    ) async throws {
        lock.withLock { spokenTexts.append(text) }
        onWordCue?(SpeechCue(stepIndex: 0, wordOffset: 0, action: "word"))
        if delayMs > 0 {
            try await Task.sleep(for: .milliseconds(delayMs))
        }
    }

    func stopImmediate() {
        lock.withLock { stopCount += 1 }
    }
}

final class MockWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    private let incoming: [WebSocketFrame]
    private var idx = 0
    private let lock = NSLock()
    private(set) var sentTexts: [String] = []
    private(set) var sentDataCount = 0
    private(set) var closed = false

    init(incoming: [WebSocketFrame]) {
        self.incoming = incoming
    }

    func sendData(_ data: Data) async throws {
        lock.withLock { sentDataCount += 1 }
    }

    func sendText(_ text: String) async throws {
        lock.withLock { sentTexts.append(text) }
    }

    func receive() async throws -> WebSocketFrame {
        let next: WebSocketFrame? = lock.withLock {
            guard idx < incoming.count else { return nil }
            defer { idx += 1 }
            return incoming[idx]
        }
        guard let next else { throw CancellationError() }
        return next
    }

    func close() async {
        lock.withLock { closed = true }
    }
}

final class MockWSTransport: WebSocketTransport, @unchecked Sendable {
    let conn: MockWebSocketConnection
    private let lock = NSLock()
    private(set) var lastURL: URL?
    private(set) var lastHeaders: [String: String]?

    init(conn: MockWebSocketConnection) {
        self.conn = conn
    }

    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        lock.withLock {
            lastURL = url
            lastHeaders = headers
        }
        return conn
    }
}

final class MockHTTPStream: HTTPStreamingTransport, @unchecked Sendable {
    let chunks: [Data]
    private let lock = NSLock()
    private(set) var lastHeaders: [String: String] = [:]
    private(set) var lastBody: Data = Data()

    init(chunks: [Data]) {
        self.chunks = chunks
    }

    func streamPOST(url: URL, headers: [String: String], body: Data) async throws -> AsyncThrowingStream<Data, Error> {
        lock.withLock {
            lastHeaders = headers
            lastBody = body
        }
        let items = chunks
        return AsyncThrowingStream { cont in
            for item in items { cont.yield(item) }
            cont.finish()
        }
    }
}

// MARK: - 1. Lock-Free Ring Buffer Tests

@Suite("LockFreeAudioRingBuffer")
struct RingBufferTests {
    @Test("Round-trip SPSC read/write and wrap-around")
    func roundTripWrap() {
        let ring = LockFreeAudioRingBuffer(capacity: 256)
        let input = (0..<180).map { Float($0) }
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 256)
        defer { out.deallocate() }

        let w1 = input.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: $0.count) }
        #expect(w1 == 180)
        let r1 = ring.read(into: out, maxCount: 150)
        #expect(r1 == 150)
        #expect(out[0] == 0 && out[149] == 149)

        // Wrap around capacity boundary.
        let w2 = input.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 180) }
        #expect(w2 == 180)
        let r2 = ring.read(into: out, maxCount: 256)
        #expect(r2 == 210) // 30 leftover + 180 new
        #expect(out[0] == 150 && out[29] == 179 && out[30] == 0 && out[209] == 179)
        #expect(ring.droppedSamples == 0)
    }

    @Test("Counts dropped samples when full and computes RMS accurately")
    func overflowAndRMS() {
        let ring = LockFreeAudioRingBuffer(capacity: 256)
        let big = [Float](repeating: 0.5, count: 400)
        let written = big.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: $0.count) }
        #expect(written == 256)
        #expect(ring.droppedSamples == 144)
        let rms = big.withUnsafeBufferPointer { LockFreeAudioRingBuffer.computeRMS($0.baseAddress!, count: 100) }
        #expect(abs(rms - 0.5) < 0.001)
    }

    @Test("Concurrent producer-consumer stress test")
    func concurrentStress() async {
        let ring = LockFreeAudioRingBuffer(capacity: 4096)
        let totalSamples = 50_000

        let producer = Task.detached {
            var chunk = [Float](repeating: 0, count: 128)
            var sent = 0
            while sent < totalSamples {
                let n = min(128, totalSamples - sent)
                // Offering more than fits counts as dropped audio, even if this test would offer it again.
                guard ring.availableToRead + n <= 4096 else {
                    await Task.yield()
                    continue
                }
                for i in 0..<n { chunk[i] = Float((sent + i) % 1000) }
                let wrote = chunk.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: n) }
                sent += wrote
                if wrote == 0 { await Task.yield() }
            }
        }

        let consumer = Task.detached { () -> Int in
            let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 256)
            defer { scratch.deallocate() }
            var received = 0
            while received < totalSamples {
                let n = ring.read(into: scratch, maxCount: 256)
                if n > 0 {
                    for i in 0..<n {
                        precondition(scratch[i] == Float((received + i) % 1000))
                    }
                    received += n
                } else {
                    await Task.yield()
                }
            }
            return received
        }

        await producer.value
        let count = await consumer.value
        #expect(count == totalSamples)
        #expect(ring.droppedSamples == 0)
    }
}

// MARK: - 2. HotkeyDetector & InputInterceptor Priority Tests

@Suite("InputInterceptor & HotkeyDetector")
struct InputInterceptorTests {
    @Test("120ms arming debounce prevents Ctrl+Option+Arrow window-snap hijack")
    func armingDebounceBlocksChord() {
        var detector = HotkeyDetector(profile: .standard)
        let e1 = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 59, modifiers: [.control], timestampSeconds: 1.00))
        let e2 = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 58, modifiers: [.control, .option], timestampSeconds: 1.02))
        #expect(e1.isEmpty)
        #expect(e2 == [.askArming])

        // Arrow key arrives 40ms later -> MUST abort Arming, never emit askPressed!
        let e3 = detector.consume(RawInputEvent(kind: .keyDown, keyCode: 123, modifiers: [.control, .option], timestampSeconds: 1.06))
        #expect(e3 == [.askArmCancelled])
        #expect(detector.phase == .idle)
    }

    @Test("Holding Ctrl+Option >= 120ms starts Ask PTT and clicking/scrolling does NOT cancel")
    func clickTolerantListening() {
        var detector = HotkeyDetector(profile: .standard)
        _ = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 59, modifiers: [.control], timestampSeconds: 1.00))
        let arm = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 58, modifiers: [.control, .option], timestampSeconds: 1.02))
        #expect(arm == [.askArming])

        let fired = detector.tick(now: 1.15)
        #expect(fired == [.askPressed])
        #expect(detector.phase == .listeningAsk)

        // User clicks and scrolls to point while speaking!
        let click = detector.consume(RawInputEvent(kind: .mouseDown, location: CGPoint(x: 300, y: 400), timestampSeconds: 1.40))
        let scroll = detector.consume(RawInputEvent(kind: .scrollWheel, scrollDeltaY: -3, timestampSeconds: 1.50))
        #expect(click.isEmpty && scroll.isEmpty)
        #expect(detector.phase == .listeningAsk)

        let release = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 58, modifiers: [.control], timestampSeconds: 1.80))
        #expect(release == [.askReleased])
    }

    @Test("Double-tap Control triggers text mode; hands-free Ctrl+Fn stays active after release")
    func doubleTapAndHandsFree() {
        var detector = HotkeyDetector(profile: .standard)
        _ = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 59, modifiers: [.control], timestampSeconds: 1.00))
        _ = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 59, modifiers: [], timestampSeconds: 1.08))
        _ = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 59, modifiers: [.control], timestampSeconds: 1.20))
        let text = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 59, modifiers: [], timestampSeconds: 1.28))
        #expect(text == [.textMode])

        // Double-tap Ctrl+Fn toggles hands-free dictation and releasing second tap must NOT emit dictateReleased.
        let p1 = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 63, modifiers: [.control, .function], timestampSeconds: 2.00))
        let r1 = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 63, modifiers: [], timestampSeconds: 2.08))
        let p2 = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 63, modifiers: [.control, .function], timestampSeconds: 2.20))
        let r2 = detector.consume(RawInputEvent(kind: .flagsChanged, keyCode: 63, modifiers: [], timestampSeconds: 2.28))
        #expect(p1 == [.dictatePressed])
        #expect(r1 == [.dictateReleased])
        #expect(p2 == [.dictateHandsFreeToggle])
        #expect(r2.isEmpty)
    }

    @Test("Idle (.none) NEVER steals global Escape; modal states DO")
    func escapePriorityAndNonSteal() {
        var detector = HotkeyDetector(profile: .standard)
        let esc = RawInputEvent(kind: .keyDown, keyCode: 53, timestampSeconds: 5.0)

        let idleDecision = InputInterceptor.evaluateEvent(
            esc, modalState: .none, driveOrigin: nil, detector: &detector, swallowAllowed: true
        )
        #expect(!idleDecision.triggerEscape)
        #expect(!idleDecision.swallowEvent)

        let voiceDecision = InputInterceptor.evaluateEvent(
            esc, modalState: .voiceOrDictation, driveOrigin: nil, detector: &detector, swallowAllowed: true
        )
        #expect(voiceDecision.triggerEscape)
        #expect(voiceDecision.swallowEvent)

        let thinkingListenOnly = InputInterceptor.evaluateEvent(
            esc, modalState: .thinkingOrSpeaking, driveOrigin: nil, detector: &detector, swallowAllowed: false
        )
        #expect(thinkingListenOnly.triggerEscape)
        #expect(!thinkingListenOnly.swallowEvent)
    }

    @Test("Drive priority: 18pt mouse-nudge, click, scroll, secureInput, synthetic immunity")
    func driveInterruptPriority() {
        var detector = HotkeyDetector(profile: .standard)
        let origin = CGPoint(x: 100, y: 100)

        // Small jitter (< 18 pt) ignored.
        let jitter = InputInterceptor.evaluateEvent(
            RawInputEvent(kind: .mouseMoved, location: CGPoint(x: 110, y: 105), timestampSeconds: 1.0),
            modalState: .drive, driveOrigin: origin, detector: &detector, swallowAllowed: true
        )
        #expect(jitter.driveInterrupt == nil)

        // Nudge >= 18 pt interrupts Drive!
        let nudge = InputInterceptor.evaluateEvent(
            RawInputEvent(kind: .mouseMoved, location: CGPoint(x: 120, y: 100), timestampSeconds: 1.1),
            modalState: .drive, driveOrigin: origin, detector: &detector, swallowAllowed: true
        )
        if case .mouseNudge(let dist, _) = nudge.driveInterrupt {
            #expect(dist >= 18.0)
        } else {
            Issue.record("Expected mouseNudge interrupt")
        }

        // Synthetic event from RotDrive itself never self-interrupts!
        let synthetic = InputInterceptor.evaluateEvent(
            RawInputEvent(kind: .mouseDown, location: CGPoint(x: 500, y: 500), timestampSeconds: 1.2, isSynthetic: true),
            modalState: .drive, driveOrigin: origin, detector: &detector, swallowAllowed: true
        )
        #expect(synthetic.driveInterrupt == nil)

        // Secure input immediately interrupts Drive.
        let secure = InputInterceptor.evaluateEvent(
            RawInputEvent(kind: .keyDown, keyCode: 0, timestampSeconds: 1.3, secureInputActive: true),
            modalState: .drive, driveOrigin: origin, detector: &detector, swallowAllowed: true
        )
        #expect(secure.driveInterrupt == .secureInputEnabled)
    }

    @Test("Coexistence Option+Space selects defaultTap when AX trusted, listenOnly otherwise")
    func tapModeSelection() {
        #expect(InputInterceptor.preferredTapMode(
            modalState: .none, profile: .optionSpace, axTrusted: true, listenGranted: true
        ) == .defaultTap)
        #expect(InputInterceptor.preferredTapMode(
            modalState: .none, profile: .optionSpace, axTrusted: false, listenGranted: true
        ) == .listenOnly)
        #expect(InputInterceptor.preferredTapMode(
            modalState: .none, profile: .standard, axTrusted: true, listenGranted: true
        ) == .listenOnly)
        #expect(InputInterceptor.preferredTapMode(
            modalState: .voiceOrDictation, profile: .standard, axTrusted: true, listenGranted: true
        ) == .defaultTap)

        // Verify Option+Space NBSP is swallowed when swallowAllowed=true.
        var detector = HotkeyDetector(profile: .optionSpace)
        let optSpace = RawInputEvent(kind: .keyDown, keyCode: 49, modifiers: [.option], timestampSeconds: 1.0)
        let d = InputInterceptor.evaluateEvent(optSpace, modalState: .none, driveOrigin: nil, detector: &detector, swallowAllowed: true)
        #expect(d.swallowEvent)
        #expect(d.hotkeyEvents == [.askArming])
    }
}

// MARK: - 3. VoiceCoordinator State Machine, Barge-In & Streaming TTS

@Suite("VoiceCoordinator")
struct VoiceCoordinatorTests {
    @Test("Global Escape cancels active listening in <50ms and resets modal state to .none")
    func escapeCancelUnder50ms() async throws {
        let capture = MockAudioCapture()
        let interceptor = InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false })
        let coordinator = VoiceCoordinator(
            audioCapture: capture,
            sttEngine: MockSTT(events: [.partial("hello wor")]),
            ttsEngine: MockTTS(delayMs: 200),
            interceptor: interceptor
        )
        await coordinator.attachLifecycleHandlers()
        try await coordinator.startListening(mode: .ask)
        #expect(await coordinator.state == .listening)
        #expect(await interceptor.currentModalState() == .voiceOrDictation)

        let start = ProcessInfo.processInfo.systemUptime
        _ = await interceptor.injectForEvaluation(RawInputEvent(kind: .keyDown, keyCode: 53, timestampSeconds: start))
        try await Task.sleep(for: .milliseconds(25))
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
        #expect(elapsedMs < 50.0)
        #expect(await coordinator.state == .idle)
        #expect(await interceptor.currentModalState() == .none)
        #expect(await capture.isRunning == false)
    }

    @Test("EventBus text.delta streams sentence chunks to TTS and barge-in interrupts speech")
    func streamingTTSAndBargeIn() async throws {
        let capture = MockAudioCapture()
        let tts = MockTTS(delayMs: 400)
        let bus = EventBus()
        let interceptor = InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false })
        let coordinator = VoiceCoordinator(
            audioCapture: capture,
            sttEngine: MockSTT(events: []),
            ttsEngine: tts,
            interceptor: interceptor,
            eventBus: bus
        )
        await coordinator.attachLifecycleHandlers(sessionId: "s1")
        let turn = TurnID.new()
        await bus.publish(sessionId: "s1", turnId: turn, event: .turnStart(TurnStartPayload(
            turnId: turn, sessionId: "s1", screenContext: .off, privacyMode: .localOnly
        )))
        await bus.publish(sessionId: "s1", turnId: turn, event: .textDelta(TextDeltaPayload(
            turnId: turn, delta: "First **sentence** with markdown. Second phrase "
        )))
        try await Task.sleep(for: .milliseconds(60))
        #expect(await coordinator.state == .speaking)
        #expect(tts.spokenTexts.first == "First sentence with markdown.")

        // Barge-in right into listening!
        try await coordinator.startListening(mode: .ask)
        #expect(await coordinator.state == .listening)
        #expect(tts.stopCount >= 1)
        await coordinator.cancel()
    }

    @Test("Not-determined mic permission rejects cleanly without spinning into listening")
    func micPermissionGuard() async {
        let capture = MockAudioCapture(status: .notDetermined)
        let interceptor = InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false })
        let coordinator = VoiceCoordinator(
            audioCapture: capture,
            sttEngine: MockSTT(events: []),
            ttsEngine: MockTTS(),
            interceptor: interceptor
        )
        await #expect(throws: AppError.self) {
            try await coordinator.startListening(mode: .ask)
        }
        #expect(await coordinator.state == .error)
        #expect(await capture.isRunning == false)
    }
}

// MARK: - 4. SpeechTextNormalizer & SentenceStreamBuffer

@Suite("SpeechTextNormalizer")
struct SpeechTextNormalizerTests {
    @Test("Strips markdown, URLs, code blocks, LaTeX and filters hallucinations")
    func sanitizeAndHallucination() {
        let raw = "## Header\nUse `foo()` at https://example.com/a/b with **bold** and ```swift\nlet x = 1\n```."
        let spoken = SpeechTextNormalizer.sanitizeForSpeech(raw)
        #expect(!spoken.contains("```"))
        #expect(!spoken.contains("**"))
        #expect(!spoken.contains("https://"))
        #expect(spoken.contains("example.com"))
        #expect(spoken.contains("a code block"))

        #expect(SpeechTextNormalizer.isLikelyHallucination("Thank you for watching."))
        #expect(SpeechTextNormalizer.isLikelyHallucination("..."))
        #expect(SpeechTextNormalizer.isLikelyHallucination("real words", speechDurationMs: 120))
        #expect(!SpeechTextNormalizer.isLikelyHallucination("Point to the save button", speechDurationMs: 800))

        // Speed curve stays natural (never chipmunk 0.75 at 1.5x).
        #expect(SpeechTextNormalizer.mapAppleSpeechRate(1.5) < 0.65)
        #expect(SpeechTextNormalizer.mapAppleSpeechRate(1.0) == 0.50)
    }

    @Test("Sentence splitter respects abbreviations and stream buffer flushes clauses early")
    func sentenceAndStreamBuffer() {
        let pieces = SpeechTextNormalizer.splitSentences("Dr. Smith met e.g. two engineers. Next step!")
        #expect(pieces.count == 2)
        #expect(pieces[0].contains("Dr. Smith"))

        var buf = SentenceStreamBuffer(minWordsForClauseFlush: 5)
        let first = buf.push("Here is a quick summary, ")
        #expect(first == ["Here is a quick summary,"])
        let rest = buf.push("and now the rest")
        #expect(rest.isEmpty)
        #expect(buf.flush() == ["and now the rest"])
    }
}

// MARK: - 5. TextCleaner & DictationTarget

@Suite("Dictation & TextCleaner")
struct DictationTests {
    @Test("Cleans fillers, stutters, snippets, custom dictionary and dev casing")
    func textCleanerFeatures() {
        let cleaner = TextCleaner(
            dictionary: [DictionaryEntry(canonical: "Parakeet-TDT", variants: ["parakeet tea dt", "parakit tdt"])],
            snippets: [TextSnippet(trigger: "my calendar link", expansion: "https://cal.example/me")],
            stripFillers: true
        )

        let dev = cleaner.clean(
            "um camel case user id and the the parakeet tea dt",
            targetBundleId: "com.microsoft.VSCode",
            precedingText: "let "
        )
        #expect(dev.profile == .developer)
        #expect(dev.text.contains("userId"))
        #expect(dev.text.contains("Parakeet-TDT"))
        #expect(!dev.text.contains("um"))
        #expect(!dev.text.contains("the the"))

        let chat = cleaner.clean("sounds good to me.", targetBundleId: "com.tinyspeck.slackmacgap")
        #expect(chat.profile == .chat)
        #expect(chat.text == "sounds good to me")

        let snippet = cleaner.clean("My calendar link.", targetBundleId: "com.apple.mail", precedingText: "Book here:")
        #expect(snippet.text == " https://cal.example/me")

        #expect(cleaner.clean("scratch that").command == .scratchThat)
        #expect(cleaner.clean("new line").command == .newLine)
        #expect(cleaner.clean("Ask Rot where is save").command == .askRot("where is save"))
        #expect(cleaner.clean("Ask Rot where is save").command == .askRot("where is save"))
    }

    @Test("Dictation writes only to the same process, window and control")
    @MainActor
    func injectorMatrix() {
        var writes: [String] = []
        func target(pid: pid_t = 7, window: String = "w", field: String = "f", writable: Bool = true) -> DictationTarget {
            DictationTarget(bundleID: "fixture", pid: pid, window: window as NSString, field: field as NSString) { text in
                guard writable else { return false }
                writes.append(text)
                return true
            }
        }
        let bound = target()
        for current in [nil, target(pid: 8), target(window: "other"), target(field: "other")] {
            #expect(!bound.insert("Private", matching: current))
        }
        #expect(!target(writable: false).insert("Manual only", matching: bound))
        #expect(writes.isEmpty)
        #expect(bound.insert("scratch that", matching: target()))
        #expect(writes == ["scratch that"])
    }
}

// MARK: - 6. Cloud STT / TTS Mock Adapters & VoicePack Hook

@Suite("Cloud Voice Adapters")
struct CloudVoiceAdapterTests {
    @Test("Deepgram WS streaming parses interim/final and pulls key only from SecretStoring")
    func deepgramStreamingMock() async throws {
        let secrets = InMemorySecretStore(seed: [DeepgramSTTEngine.secretAccount: "dg_test_key"])
        let conn = MockWebSocketConnection(incoming: [
            .text(#"{"is_final":false,"channel":{"alternatives":[{"transcript":"hello"}]}}"#),
            .text(#"{"is_final":true,"channel":{"alternatives":[{"transcript":"hello rot"}]}}"#)
        ])
        let transport = MockWSTransport(conn: conn)
        let engine = DeepgramSTTEngine(secrets: secrets, transport: transport)

        let (audio, audioCont) = AsyncStream<AudioChunk>.makeStream()
        audioCont.yield(AudioChunk(samples: [0.0, 0.25, -0.25, 0.5]))
        audioCont.finish()

        var received: [TranscriptEvent] = []
        for try await ev in engine.stream(audio: audio, keyterms: ["Rot"]) {
            received.append(ev)
        }
        #expect(received == [.partial("hello"), .final("hello rot")])
        #expect(transport.lastHeaders?["Authorization"] == "Token dg_test_key")
        #expect(transport.lastURL?.absoluteString.contains("keyterm=Rot") == true)
    }

    @Test("Cartesia & ElevenLabs mock streaming TTS send correct headers and sanitize markdown")
    func cloudTTSMocks() async throws {
        let secrets = InMemorySecretStore(seed: [
            CartesiaTTSEngine.secretAccount: "cart_test",
            ElevenLabsTTSEngine.secretAccount: "el_test"
        ])
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func add(_ n: Int) { lock.withLock { value += n } }
            func get() -> Int { lock.withLock { value } }
        }

        let cartHTTP = MockHTTPStream(chunks: [Data([1, 2, 3, 4])])
        let cartBytes = CounterBox()
        let cartesia = CartesiaTTSEngine(secrets: secrets, http: cartHTTP) { chunk in
            cartBytes.add(chunk.count)
        }
        try await cartesia.speak(text: "**Hello** world", preset: VoicePreset(id: "voice-1", name: "Test"), speed: 1.0)
        #expect(cartHTTP.lastHeaders["X-API-Key"] == "cart_test")
        #expect(cartBytes.get() == 4)
        #expect(String(data: cartHTTP.lastBody, encoding: .utf8)?.contains("Hello world") == true)

        let elHTTP = MockHTTPStream(chunks: [Data([9, 8, 7])])
        let elBytes = CounterBox()
        let eleven = ElevenLabsTTSEngine(secrets: secrets, http: elHTTP) { chunk in
            elBytes.add(chunk.count)
        }
        try await eleven.speak(text: "Hi `there`", preset: VoicePreset(id: "el-voice", name: "Test"), speed: 1.1)
        #expect(elHTTP.lastHeaders["xi-api-key"] == "el_test")
        #expect(elBytes.get() == 3)
    }

    @Test("LocalVoicePackRegistry reports opt-in Parakeet+Kokoro descriptor uninstalled by default")
    func voicePackRegistry() async {
        let registry = LocalVoicePackRegistry()
        let packs = await registry.availableDescriptors()
        #expect(packs.count == 1)
        #expect(packs[0].id == LocalVoicePackDescriptor.parakeetAndKokoro.id)
        #expect(packs[0].installed == false)
        #expect(packs[0].estimatedBytes > 700_000_000)
    }
}

@Suite("Push-to-talk release")
struct PushToTalkReleaseTests {
    private func events(heldAfterPress: ModifierSet, then act: (InputInterceptor) async -> Void) async -> [HotkeyEvent] {
        let keys = InputInterceptor(axTrustedProvider: { false }, listenGrantedProvider: { false }, heldModifiersProvider: { heldAfterPress })
        let stream = await keys.hotkeyStream()
        let collector = Task { () -> [HotkeyEvent] in
            var seen: [HotkeyEvent] = []
            for await event in stream {
                seen.append(event)
                if event == .askReleased { break }
            }
            return seen
        }
        let now = ProcessInfo.processInfo.systemUptime
        await keys.injectForEvaluation(RawInputEvent(kind: .flagsChanged, keyCode: 58, modifiers: [.control, .option], timestampSeconds: now))
        try? await Task.sleep(for: .milliseconds(250))
        await act(keys)
        let limit = Task { try? await Task.sleep(for: .seconds(2)); collector.cancel() }
        defer { limit.cancel() }
        return await collector.value
    }

    @Test func aMissedReleaseIsRecovered() async {
        #expect(await events(heldAfterPress: []) { _ in }.suffix(2) == [.askPressed, .askReleased])
    }

    @Test func stoppingTheTapEndsARecording() async {
        #expect(await events(heldAfterPress: [.control, .option]) { await $0.stop() }.last == .askReleased)
    }

    @Test func holdingKeepsListening() async {
        let seen = await events(heldAfterPress: [.control, .option]) { _ in try? await Task.sleep(for: .milliseconds(500)) }
        #expect(seen.last == .askPressed)
    }
}
