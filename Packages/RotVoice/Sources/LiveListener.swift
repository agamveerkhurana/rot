import RotCore
import RotPlatform
import Foundation

public enum LiveSpeechEvent: Equatable, Sendable {
    case level(Float)
    case partial(String)
    case utterance(String)
    case failed(String)
}

/// Always-listening transcription: one microphone session, many utterances.
///
/// Audio is fed to recogniser streams back to back, and a stream is closed only during a silence. Every
/// sample reaches exactly one stream, so nothing is lost or repeated at a boundary; closing the input makes
/// the recogniser answer at once instead of on its own ~1 s cadence; and no stream grows for an hour.
/// All timing is counted in audio samples, so it needs no clock.
public actor LiveListener {
    private struct Segment {
        let id: Int
        var input: AsyncStream<AudioChunk>.Continuation?
        var task: Task<Void, Never>?
        var chunks: [AudioChunk] = []   // replayed if the recogniser fails
        var finals: [String] = []
        var partial = ""
        var heard = false
        var done = false
        var age: Double = 0
        var changedAt: Double = 0

        var text: String {
            let all = (finals + [partial])
                .filter { $0.contains { $0.isLetter || $0.isNumber } }
                .joined(separator: " ")
            return SpeechTextNormalizer.isLikelyHallucination(all) ? "" : all
        }
    }

    private static let unfinished: Set<String> = [
        "and", "in", "or", "but", "so", "because", "the", "a", "an", "to", "of", "with", "for", "my", "your", "then",
        "um", "uh", "erm",
        // How a trailing "and" is often heard.
        "ann", "anne"
    ]

    private let audio: any AudioCapturing
    private let stt: any STTEngine
    private let pause: Double
    private let locale: Locale
    private let logger = DiagnosticLogger(category: "live-listener")

    private var events: AsyncStream<LiveSpeechEvent>.Continuation?
    private var running = false
    private var muted = false
    private var ignoring = false
    private var session = 0
    private var micTask: Task<Void, any Error>?
    private var pump: Task<Void, Never>?
    private var micID = 0
    private var reopens = 0
    private var freshSamples = 0

    private var segments: [Segment] = []   // oldest first; the last one is taking audio
    private var nextID = 0
    private var failures = 0
    private var flushing = false

    private var now: Double = 0
    private var lastSpeech: Double = -.infinity
    private var lastChange: Double = 0
    private var lastPartial = ""
    private var quietest: [Float] = [0.005]   // per half second, for the room's noise level
    private var bucketAge: Double = 0
    private var meterPeak: Float = 0
    private var meterAge: Double = 0

    public init(
        audio: any AudioCapturing,
        stt: any STTEngine,
        pause: Duration = .milliseconds(700),
        locale: Locale = Locale(identifier: "en-US")
    ) {
        self.audio = audio
        self.stt = stt
        self.pause = Double(pause.components.seconds) + Double(pause.components.attoseconds) / 1e18
        self.locale = locale
    }

    public func start() async throws -> AsyncStream<LiveSpeechEvent> {
        await stop()
        let diagnostic = await audio.checkPermission()
        guard diagnostic.status == .authorized else {
            throw AppError(code: .permissionDenied,
                userMessage: diagnostic.status == .notDetermined ? "Microphone permission required. Allow access and try again." : diagnostic.userMessage,
                technicalDetail: "mic=\(diagnostic.status.rawValue)")
        }
        try await stt.checkAvailability(locale: locale)
        let (stream, continuation) = AsyncStream<LiveSpeechEvent>.makeStream()
        events = continuation
        running = true
        muted = false
        ignoring = false
        reopens = 0
        failures = 0
        now = 0
        lastSpeech = -.infinity
        lastChange = 0
        quietest = [0.005]
        openSegment()
        do {
            try await syncMic()
        } catch {
            await stop()
            throw error
        }
        return stream
    }

    public func setMuted(_ muted: Bool) async {
        guard running, muted != self.muted else { return }
        self.muted = muted
        if muted {
            try? await syncMic()
            events?.yield(.level(0))
            // What was said before muting still counts.
            if self.muted { flush() }
        } else {
            do { try await syncMic() } catch { await recover() }
        }
    }

    /// While Rot talks or works, what the microphone picks up goes nowhere. The microphone itself stays open,
    /// so listening again takes no time.
    public func setIgnoring(_ on: Bool) {
        guard running, on != ignoring else { return }
        ignoring = on
        guard on else { return }
        for segment in segments {
            segment.input?.finish()
            segment.task?.cancel()
        }
        segments.removeAll()
        flushing = false
        lastSpeech = -.infinity
        if !lastPartial.isEmpty { events?.yield(.partial("")) }
        lastPartial = ""
        events?.yield(.level(0))
        openSegment()
    }

    /// Push-to-talk release: send what was said so far without waiting for a pause.
    public func flush() {
        guard running else { return }
        flushing = true
        if let open = segments.last, open.heard || !open.text.isEmpty { cut() }
        evaluate()
    }

    public func stop() async {
        guard running else { return }
        running = false
        session += 1
        flushing = false
        for segment in segments {
            segment.input?.finish()
            segment.task?.cancel()
        }
        segments.removeAll()
        lastPartial = ""
        events?.finish()
        events = nil
        try? await syncMic()
    }

    // MARK: - Microphone

    /// Opens or closes the microphone to match what is wanted now. Calls run one after another.
    private func syncMic() async throws {
        let previous = micTask
        let task = Task {
            _ = await previous?.result
            try await self.applyMic()
        }
        micTask = task
        try await task.value
    }

    private func applyMic() async throws {
        guard running, !muted else {
            guard pump != nil else { return }
            pump?.cancel()
            pump = nil
            micID += 1
            await audio.stopCapture()
            return
        }
        guard pump == nil else { return }
        let capture = try await audio.startCapture(enableVoiceProcessing: false)
        guard running, !muted else {
            await audio.stopCapture()
            return
        }
        micID += 1
        let id = micID
        freshSamples = 0
        pump = Task { [weak self] in
            for await chunk in capture.audio {
                if Task.isCancelled { return }
                await self?.ingest(chunk, mic: id)
            }
            await self?.micEnded(id)
        }
    }

    /// The stream ending on its own means the input route changed (AirPods in or out).
    private func micEnded(_ id: Int) async {
        guard id == micID, running, !muted else { return }
        pump = nil
        await recover()
    }

    private func recover() async {
        let mine = session
        while running, !muted, session == mine {
            reopens += 1
            guard reopens <= 4 else { return await fail("The microphone stopped working. Check your audio input device.") }
            try? await Task.sleep(for: .milliseconds(150 * reopens))
            do {
                try await syncMic()
                return
            } catch {
                logger.warning("mic_reopen_failed", detail: String(describing: type(of: error)))
            }
        }
    }

    private func fail(_ message: String) async {
        events?.yield(.failed(message))
        await stop()
    }

    // MARK: - Timing

    private func ingest(_ chunk: AudioChunk, mic: Int) {
        guard running, !muted, mic == micID, !chunk.samples.isEmpty, !segments.isEmpty else { return }
        let duration = Double(chunk.samples.count) / chunk.sampleRate
        now += duration
        freshSamples += chunk.samples.count
        if freshSamples > 32_000 { reopens = 0 }
        guard !ignoring else { return }

        let rms = chunk.rms > 0 ? chunk.rms : (chunk.samples.reduce(0) { $0 + $1 * $1 } / Float(chunk.samples.count)).squareRoot()
        let level = min(1, rms * 8)
        meterPeak = max(meterPeak, level)
        meterAge += duration
        if meterAge >= 0.05 {
            events?.yield(.level(meterPeak))
            meterPeak = 0
            meterAge = 0
        }

        bucketAge += duration
        if bucketAge >= 0.5 {
            bucketAge = 0
            quietest.append(level)
            if quietest.count > 8 { quietest.removeFirst() }
        } else {
            quietest[quietest.count - 1] = min(quietest[quietest.count - 1], level)
        }
        let threshold = min(0.35, max(0.03, (quietest.min() ?? 0) * 2.5))

        let last = segments.count - 1
        if level > threshold {
            lastSpeech = now
            segments[last].heard = true
        }
        segments[last].age += duration
        segments[last].chunks.append(chunk)
        segments[last].input?.yield(chunk)

        let open = segments[last]
        let quiet = now - lastSpeech
        let spoke = open.heard || !open.text.isEmpty
        if spoke && quiet >= min(0.35, pause / 2)
            || !open.text.isEmpty && now - open.changedAt >= 3   // a room too loud to ever fall quiet
            || spoke && open.age >= 45 && quiet >= 0.1
            || spoke && open.age >= 60
            || !spoke && open.age >= 30 {
            cut()
        }
        evaluate()
    }

    private func evaluate() {
        let text = joined()
        if text != lastPartial {
            lastPartial = text
            lastChange = now
            if !text.isEmpty { events?.yield(.partial(text)) }
        }
        // A closed stream with nothing in it has nothing more to say.
        let open = segments.last?.id
        segments.removeAll { $0.done && $0.id != open && $0.text.isEmpty }
        let waiting = segments.dropLast().contains { !$0.done }
        guard !text.isEmpty else {
            if !waiting { flushing = false }
            return
        }
        guard !waiting else { return }
        if !flushing {
            guard segments.last?.text.isEmpty == true else { return }
            let needed = Self.isUnfinished(text) ? max(pause, 1.1) : pause
            guard now - lastSpeech >= needed || now - lastChange >= 3.5 else { return }
        }
        flushing = false
        lastPartial = ""
        segments.removeFirst(segments.count - 1)
        events?.yield(.utterance(text))
    }

    static func isUnfinished(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: ".?! "))
        if trimmed.hasSuffix(",") || trimmed.hasSuffix("-") || text.hasSuffix("…") || text.hasSuffix("...") { return true }
        return unfinished.contains(trimmed.split(separator: " ").last?.lowercased() ?? "")
    }

    private func joined() -> String {
        var result = ""
        for text in segments.map(\.text) where !text.isEmpty {
            // The recogniser puts a full stop where we cut it off; take it back mid-thought.
            if Self.isUnfinished(result) { result = result.trimmingCharacters(in: CharacterSet(charactersIn: ".?!… ")) }
            result += result.isEmpty ? text : " " + text
        }
        return result
    }

    // MARK: - Recogniser streams

    private func openSegment() {
        nextID += 1
        segments.append(Segment(id: nextID, changedAt: now))
        connect(segments.count - 1)
    }

    private func connect(_ index: Int) {
        let id = segments[index].id
        let (input, continuation) = AsyncStream<AudioChunk>.makeStream()
        let results = stt.stream(audio: input, locale: locale, keyterms: [])
        segments[index].input = continuation
        segments[index].task = Task { [weak self] in
            do {
                for try await event in results {
                    await self?.heard(event, segment: id)
                }
                await self?.finished(id)
            } catch {
                await self?.failed(id, error)
            }
        }
    }

    /// Closes the stream taking audio and starts the next in the same step, so no audio falls between.
    private func cut() {
        let index = segments.count - 1
        segments[index].input?.finish()
        segments[index].input = nil
        let id = segments[index].id
        openSegment()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            await self?.expire(id)
        }
    }

    private func heard(_ event: TranscriptEvent, segment id: Int) {
        guard let index = segments.firstIndex(where: { $0.id == id }), !segments[index].done else { return }
        switch event {
        case .partial(let text):
            segments[index].partial = text
        case .final(let text):
            segments[index].finals.append(text)
            segments[index].partial = ""
        }
        segments[index].changedAt = now
        evaluate()
    }

    private func finished(_ id: Int) async {
        guard let index = segments.firstIndex(where: { $0.id == id }), !segments[index].done else { return }
        // A stream that ends while still being fed has failed.
        if segments[index].input != nil { return await failed(id, CancellationError()) }
        failures = 0
        segments[index].done = true
        segments[index].chunks = []
        evaluate()
    }

    private func failed(_ id: Int, _ error: any Error) async {
        guard let index = segments.firstIndex(where: { $0.id == id }), !segments[index].done else { return }
        logger.warning("live_stt_failed", detail: String(describing: type(of: error)))
        failures += 1
        guard failures <= 3 else {
            return await fail((error as? AppError)?.userMessage ?? "Speech recognition stopped working.")
        }
        let closed = segments[index].input == nil
        segments[index].finals = []
        segments[index].partial = ""
        connect(index)
        for chunk in segments[index].chunks { segments[index].input?.yield(chunk) }
        if closed {
            segments[index].input?.finish()
            segments[index].input = nil
        }
    }

    /// A recogniser that never answers must not hold the utterance back forever.
    private func expire(_ id: Int) {
        guard let index = segments.firstIndex(where: { $0.id == id }), !segments[index].done else { return }
        segments[index].task?.cancel()
        segments[index].done = true
        segments[index].chunks = []
        evaluate()
    }
}
