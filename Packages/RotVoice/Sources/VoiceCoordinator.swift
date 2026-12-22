import RotCore
import RotPlatform
import Foundation

public struct VoiceSnapshot: Equatable, Sendable {
    public let state: VoiceState
    public let mode: VoiceMode
    public let partialTranscript: String
    public let level: Float
    public let activeTurnId: TurnID?

    public init(
        state: VoiceState,
        mode: VoiceMode,
        partialTranscript: String,
        level: Float,
        activeTurnId: TurnID?
    ) {
        self.state = state
        self.mode = mode
        self.partialTranscript = partialTranscript
        self.level = level
        self.activeTurnId = activeTurnId
    }
}

/// Unified streaming voice orchestrator implementing `RotCore.VoiceServicing`.
/// - Monotonic `generation` prevents stale callbacks or teardown races (zero `busy` lockout!).
/// - Subscribes to `EventBus` `text.delta` to drive sentence-level streaming TTS directly.
/// - Registers a single global Escape handler via `InputInterceptor` for `<50 ms` cancel/barge-in.
public actor VoiceCoordinator: VoiceServicing {
    private let logger = DiagnosticLogger(category: "voice-coordinator")
    private let audioCapture: any AudioCapturing
    private let sttEngine: any STTEngine
    private let ttsEngine: any TTSEngine
    private let interceptor: any InputIntercepting
    private let eventBus: (any EventSubscribing)?
    private let onTranscriptSubmitted: (@Sendable (VoiceMode, String, TurnID) async -> Void)?
    private let onWordCue: (@Sendable (SpeechCue) -> Void)?

    private var _state: VoiceState = .idle
    private var activeMode: VoiceMode = .ask
    private var partialTranscript = ""
    private var currentLevel: Float = 0
    private var activeTurnId: TurnID?
    private var generation: UInt64 = 0
    private var speed: Double = 1.0
    private var voicePreset: VoicePreset = .systemAuto
    private var locale: Locale = Locale(identifier: "en-US")
    private var keyterms: [String] = []
    private var cleaner: TextCleaner

    private typealias CaptureStreams = (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>)
    private var opening: Task<CaptureStreams, Error>?
    private var closing: Task<Void, Never>?
    private var captureOwner: UInt64?
    private var sttTask: Task<Void, Never>?
    private var levelTask: Task<Void, Never>?
    private var speakTask: Task<Void, Never>?
    private var eventStreamTask: Task<Void, Never>?
    private var sentenceQueue: [String] = []
    private var streamBuffer = SentenceStreamBuffer()
    private var isDrainingSpeech = false
    private var escapeHandlerID: UUID?
    private var snapshotContinuations: [UUID: AsyncStream<VoiceSnapshot>.Continuation] = [:]

    public var state: VoiceState { _state }

    public init(
        audioCapture: any AudioCapturing = AudioSession(),
        sttEngine: any STTEngine = AppleNativeSTTEngine(),
        ttsEngine: any TTSEngine = AppleEnhancedTTSEngine(),
        interceptor: any InputIntercepting,
        eventBus: (any EventSubscribing)? = nil,
        cleaner: TextCleaner = TextCleaner(),
        onTranscriptSubmitted: (@Sendable (VoiceMode, String, TurnID) async -> Void)? = nil,
        onWordCue: (@Sendable (SpeechCue) -> Void)? = nil
    ) {
        self.audioCapture = audioCapture
        self.sttEngine = sttEngine
        self.ttsEngine = ttsEngine
        self.interceptor = interceptor
        self.eventBus = eventBus
        self.cleaner = cleaner
        self.onTranscriptSubmitted = onTranscriptSubmitted
        self.onWordCue = onWordCue
    }

    public func snapshots() -> AsyncStream<VoiceSnapshot> {
        let id = UUID()
        let initial = currentSnapshot()
        return AsyncStream(bufferingPolicy: .bufferingNewest(32)) { continuation in
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSnapshotSubscriber(id) }
            }
            self.addSnapshotSubscriber(id: id, continuation: continuation, initial: initial)
        }
    }

    private func addSnapshotSubscriber(
        id: UUID,
        continuation: AsyncStream<VoiceSnapshot>.Continuation,
        initial: VoiceSnapshot
    ) {
        snapshotContinuations[id] = continuation
        continuation.yield(initial)
    }

    private func removeSnapshotSubscriber(_ id: UUID) {
        snapshotContinuations.removeValue(forKey: id)
    }

    public func attachLifecycleHandlers(sessionId: String? = nil) async {
        if escapeHandlerID == nil {
            escapeHandlerID = await interceptor.registerEscapeHandler { [weak self] in
                Task { await self?.cancel() }
            }
        }
        if eventStreamTask == nil, let eventBus {
            let stream = await eventBus.subscribe(sessionId: sessionId)
            eventStreamTask = Task { [weak self] in
                for await envelope in stream {
                    await self?.handleEvent(envelope)
                }
            }
        }
    }

    public func detachLifecycleHandlers() async {
        await cancel()
        if let id = escapeHandlerID {
            await interceptor.unregisterHandler(id: id)
            escapeHandlerID = nil
        }
        eventStreamTask?.cancel()
        eventStreamTask = nil
    }

    public func configure(
        preset: VoicePreset? = nil,
        speed: Double? = nil,
        locale: Locale? = nil,
        keyterms: [String]? = nil,
        cleaner: TextCleaner? = nil
    ) {
        if let preset { self.voicePreset = preset }
        if let speed { self.speed = min(1.75, max(0.6, speed)) }
        if let locale { self.locale = locale }
        if let keyterms { self.keyterms = keyterms }
        if let cleaner { self.cleaner = cleaner }
    }

    public func startListening(mode: VoiceMode) async throws {
        try await startListening(mode: mode, turnId: .new())
    }

    public func startListening(mode: VoiceMode, turnId: TurnID) async throws {
        guard _state != .arming, _state != .listening else { return }
        generation &+= 1
        let myGen = generation
        activeMode = mode
        activeTurnId = turnId
        partialTranscript = ""
        currentLevel = 0
        _state = .arming
        publishSnapshot()
        await interruptActiveWork()
        guard generation == myGen else { return }
        await interceptor.setModalState(.voiceOrDictation)
        let audioStream: AsyncStream<AudioChunk>, levelStream: AsyncStream<Float>
        do {
            let diag = await audioCapture.checkPermission()
            guard generation == myGen else { return }
            guard diag.status == .authorized else {
                throw AppError(code: .permissionDenied,
                    userMessage: diag.status == .notDetermined ? "Microphone permission required. Allow access and press talk again." : diag.userMessage,
                    technicalDetail: "mic=\(diag.status.rawValue)")
            }
            try await sttEngine.checkAvailability(locale: locale)
            guard generation == myGen else { return }
            try Task.checkCancellation()
            let startup = Task { [audioCapture] in
                try Task.checkCancellation()
                return try await audioCapture.startCapture(enableVoiceProcessing: false)
            }
            opening = startup
            captureOwner = myGen
            let captured = try await startup.value
            guard generation == myGen, captureOwner == myGen else { return }
            try Task.checkCancellation()
            opening = nil
            audioStream = captured.audio
            levelStream = captured.levels
        } catch {
            guard generation == myGen else { return }
            await handleSTTError(error, generation: myGen)
            if generation == myGen { throw error }
            return
        }
        _state = .listening
        publishSnapshot()
        logger.info("voice_listen_start", detail: "mode=\(mode.rawValue)")

        levelTask = Task { [weak self] in
            for await level in levelStream {
                await self?.updateLevel(level, generation: myGen)
            }
        }

        let stt = sttEngine
        let loc = locale
        let terms = keyterms
        sttTask = Task { [weak self] in
            do {
                var finalParts: [String] = []
                for try await ev in stt.stream(audio: audioStream, locale: loc, keyterms: terms) {
                    if Task.isCancelled { return }
                    switch ev {
                    case .partial(let text):
                        await self?.updatePartial(text, generation: myGen)
                    case .final(let text):
                        finalParts.append(text)
                        await self?.updatePartial(finalParts.joined(separator: " "), generation: myGen)
                    }
                }
                let combined = finalParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                await self?.finalizeSTT(combined, generation: myGen, turnId: turnId, mode: mode)
            } catch {
                await self?.handleSTTError(error, generation: myGen)
            }
        }
    }

    public func stopListening() async {
        if _state == .arming {
            await cancel()
            return
        }
        guard _state == .listening else { return }
        _state = .transcribing
        publishSnapshot()
        logger.info("voice_listen_stop")
        await finishCapture()
    }

    /// Exactly one stop per hardware open, even if release raced a suspended start.
    /// New starts join the previous close so a delayed stop cannot kill a new mic.
    private func finishCapture() async {
        levelTask?.cancel()
        levelTask = nil
        currentLevel = 0
        if captureOwner != nil {
            captureOwner = nil
            let startup = opening
            opening = nil
            startup?.cancel()
            closing = Task { [audioCapture] in
                _ = await startup?.result
                await audioCapture.stopCapture()
            }
        }
        await closing?.value
    }

    public func finishLocalCommand(turnId: TurnID) async {
        guard activeTurnId == turnId, _state == .thinking else { return }
        activeTurnId = nil
        _state = .idle
        await interceptor.setModalState(.none)
        publishSnapshot()
    }

    public func cancelAnswer(ownedBy turnId: TurnID) async {
        guard activeTurnId == turnId, _state == .speaking || _state == .thinking else { return }
        await cancel()
    }

    public func cancel() async {
        generation &+= 1
        let myGen = generation
        _state = .idle
        partialTranscript = ""
        currentLevel = 0
        activeTurnId = nil
        await interruptActiveWork()
        guard generation == myGen else { return }
        await interceptor.setModalState(.none)
        publishSnapshot()
    }

    public func speak(text: String, turnId: TurnID) async {
        let clean = SpeechTextNormalizer.sanitizeForSpeech(text)
        guard !Task.isCancelled, !clean.isEmpty, _state != .arming, _state != .listening, _state != .transcribing else { return }
        // Retire any queue still playing. Its generation is stale, so it could never hand over by itself.
        if isDrainingSpeech { haltSpeechQueue() }
        generation &+= 1
        let myGen = generation
        activeTurnId = turnId
        sentenceQueue = SpeechTextNormalizer.splitSentences(clean)
        streamBuffer.reset()
        _state = .speaking
        await interceptor.setModalState(.thinkingOrSpeaking)
        guard myGen == generation, activeTurnId == turnId, _state == .speaking else { return }
        publishSnapshot()
        drainSpeechQueue(generation: myGen)
    }

    /// A delayed dismissal must never silence an unrelated answer.
    public func stopSpeaking(ownedBy turnId: TurnID) async {
        guard activeTurnId == turnId, _state == .speaking else { return }
        await stopSpeaking()
    }

    public func stopSpeaking() async {
        ttsEngine.stopImmediate()
        speakTask?.cancel()
        speakTask = nil
        sentenceQueue.removeAll()
        streamBuffer.reset()
        isDrainingSpeech = false
        if _state == .speaking {
            _state = .idle
            await interceptor.setModalState(.none)
            publishSnapshot()
        }
    }

    /// Consumes `EventBus` turn events for zero-gap sentence-streaming TTS.
    public func handleEvent(_ envelope: EventEnvelope) async {
        guard _state != .arming, _state != .listening, _state != .transcribing else { return }
        switch envelope.event {
        case .turnStart(let start):
            if _state != .listening {
                if isDrainingSpeech {
                    haltSpeechQueue()
                    generation &+= 1
                }
                activeTurnId = start.turnId
                streamBuffer.reset()
                sentenceQueue.removeAll()
                _state = .thinking
                await interceptor.setModalState(.thinkingOrSpeaking)
                publishSnapshot()
            }
        case .textDelta(let delta):
            guard activeTurnId == nil || activeTurnId == delta.turnId else { return }
            activeTurnId = delta.turnId
            let ready = streamBuffer.push(delta.delta)
            if !ready.isEmpty {
                sentenceQueue.append(contentsOf: ready)
                if _state != .speaking {
                    _state = .speaking
                    await interceptor.setModalState(.thinkingOrSpeaking)
                    publishSnapshot()
                }
                drainSpeechQueue(generation: generation)
            }
        case .turnEnd(let end):
            guard activeTurnId == end.turnId else { return }
            let tail = streamBuffer.flush()
            if !tail.isEmpty {
                sentenceQueue.append(contentsOf: tail)
                if _state != .speaking {
                    _state = .speaking
                    await interceptor.setModalState(.thinkingOrSpeaking)
                    publishSnapshot()
                }
                drainSpeechQueue(generation: generation)
            } else if !isDrainingSpeech && _state == .thinking {
                _state = .idle
                await interceptor.setModalState(.none)
                publishSnapshot()
            }
        case .turnCancelled(let cancelled):
            guard activeTurnId == cancelled.turnId else { return }
            await cancel()
        case .turnError:
            guard let id = envelope.turnId, id == activeTurnId else { return }
            await stopSpeaking()
            _state = .error
            await interceptor.setModalState(.none)
            publishSnapshot()
        default:
            break
        }
    }

    private func haltSpeechQueue() {
        ttsEngine.stopImmediate()
        speakTask?.cancel()
        speakTask = nil
        sentenceQueue.removeAll()
        isDrainingSpeech = false
    }

    private func interruptActiveWork() async {
        sttTask?.cancel()
        sttTask = nil
        levelTask?.cancel()
        levelTask = nil
        speakTask?.cancel()
        speakTask = nil
        sentenceQueue.removeAll()
        streamBuffer.reset()
        isDrainingSpeech = false
        ttsEngine.stopImmediate()
        await finishCapture()
    }

    private func updateLevel(_ level: Float, generation myGen: UInt64) {
        guard generation == myGen, _state == .listening else { return }
        currentLevel = level
        publishSnapshot()
    }

    private func updatePartial(_ text: String, generation myGen: UInt64) {
        guard generation == myGen, _state == .listening || _state == .transcribing else { return }
        partialTranscript = text
        publishSnapshot()
    }

    private func finalizeSTT(_ rawText: String, generation myGen: UInt64, turnId: TurnID, mode: VoiceMode) async {
        guard generation == myGen else { return }
        if captureOwner == myGen, await !audioCapture.isRunning {
            await handleSTTError(AppError(code: .voiceFailed, userMessage: "The audio device changed."), generation: myGen)
            return
        }
        guard generation == myGen else { return }
        await finishCapture()
        guard generation == myGen else { return }
        sttTask = nil
        let candidate = rawText.isEmpty ? partialTranscript : rawText
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if SpeechTextNormalizer.isLikelyHallucination(trimmed) {
            logger.info("voice_filtered_empty_or_hallucination")
            _state = .idle
            partialTranscript = ""
            currentLevel = 0
            activeTurnId = nil
            await interceptor.setModalState(.none)
            publishSnapshot()
            return
        }

        let cleaned = mode == .dictate ? cleaner.clean(trimmed, interpretCommands: false).text : trimmed
        partialTranscript = cleaned
        if mode == .ask || mode == .command {
            _state = .thinking
            await interceptor.setModalState(.thinkingOrSpeaking)
        } else {
            _state = .idle
            await interceptor.setModalState(.none)
        }
        publishSnapshot()
        guard generation == myGen, !Task.isCancelled else { return }
        logger.info("voice_stt_final", detail: "chars=\(cleaned.count) mode=\(mode.rawValue)")
        await onTranscriptSubmitted?(mode, cleaned, turnId)
    }

    private func handleSTTError(_ error: Error, generation myGen: UInt64) async {
        guard generation == myGen else { return }
        await finishCapture()
        guard generation == myGen else { return }
        sttTask = nil
        partialTranscript = ""
        activeTurnId = nil
        logger.warning("voice_stt_error", detail: String(describing: type(of: error)))
        _state = .error
        await interceptor.setModalState(.none)
        publishSnapshot()
    }

    private func drainSpeechQueue(generation myGen: UInt64) {
        guard !isDrainingSpeech, !sentenceQueue.isEmpty else { return }
        isDrainingSpeech = true
        let tts = ttsEngine
        let preset = voicePreset
        let spd = speed
        let lang = locale.identifier
        let cue = onWordCue
        let log = logger

        speakTask = Task { [weak self] in
            while let next = await self?.popNextSentence(generation: myGen) {
                if Task.isCancelled { break }
                do {
                    try await tts.speak(text: next, preset: preset, speed: spd, languageCode: lang, onWordCue: cue)
                } catch is CancellationError {
                    break
                } catch {
                    log.warning("tts_chunk_failed", detail: String(describing: type(of: error)))
                }
            }
            await self?.finishSpeechDrain(generation: myGen)
        }
    }

    private func popNextSentence(generation myGen: UInt64) -> String? {
        guard generation == myGen, !sentenceQueue.isEmpty else { return nil }
        return sentenceQueue.removeFirst()
    }

    private func finishSpeechDrain(generation myGen: UInt64) async {
        guard generation == myGen else { return }
        isDrainingSpeech = false
        if sentenceQueue.isEmpty && _state == .speaking {
            _state = .idle
            await interceptor.setModalState(.none)
            publishSnapshot()
        }
    }

    private func currentSnapshot() -> VoiceSnapshot {
        VoiceSnapshot(
            state: _state,
            mode: activeMode,
            partialTranscript: partialTranscript,
            level: currentLevel,
            activeTurnId: activeTurnId
        )
    }

    private func publishSnapshot() {
        let snap = currentSnapshot()
        for cont in snapshotContinuations.values {
            cont.yield(snap)
        }
    }
}
