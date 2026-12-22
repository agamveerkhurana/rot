import RotCore
import RotUI
import RotVoice
import Foundation

/// Says Rot's replies aloud, one after another, shows each as it is said, and tells its own words from the user's.
@MainActor
final class LiveVoice {
    private struct Line {
        let text: String
        /// Puts the text on screen, when its turn to be said comes. Nil for words that are on screen already.
        let show: (() -> Void)?
    }

    private let engine: any TTSEngine
    var isOn = true
    var speed = 1.0
    /// The words being said, and nil when none are.
    var onCaption: ((LiveCaption?) -> Void)?
    /// It started or stopped speaking.
    var onChange: (() -> Void)?

    private var waiting: [Line] = []
    private var speaking: Task<Void, Never>?
    private var turn = 0
    /// Everything said in this stretch of speech.
    private var said = ""
    private var endedAt = ContinuousClock.now - .seconds(60)
    private var overlapped = false

    // A reply the model speaks itself
    private var stream: SpeechStream?
    private var streamed = ""
    private var streamEnded = false

    /// The recogniser is about this far behind the loudspeaker.
    private static let echo = Duration.milliseconds(1500)

    init(engine: any TTSEngine) { self.engine = engine }

    var isSpeaking: Bool { speaking != nil || stream != nil }
    private var isNear: Bool { isSpeaking || endedAt.duration(to: .now) < Self.echo }

    func warmUp() {
        guard isOn, let engine = engine as? NaturalTTSEngine else { return }
        Task.detached(priority: .utility) { await engine.warmUp() }
    }

    func say(_ text: String, show: (() -> Void)? = nil) {
        guard isOn, text.contains(where: { $0.isLetter || $0.isNumber }) else { show?(); return }
        said = isNear ? said + " " + text : text
        waiting.append(Line(text: text, show: show))
        guard speaking == nil else { return }
        turn += 1
        let id = turn
        speaking = Task { [weak self] in
            // Two voices at once would be a muddle.
            while self?.stream != nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(40)) }
            while let self, !Task.isCancelled, !self.waiting.isEmpty { await self.speak(self.waiting.removeFirst(), turn: id) }
            guard let self, self.turn == id, self.speaking != nil else { return }
            self.speaking = nil
            self.endedAt = .now
            self.onChange?()
        }
        onChange?()
    }

    private func speak(_ line: Line, turn id: Int) async {
        let pieces = NaturalTTSEngine.pieces(of: line.text), shows = line.show != nil
        let sizes = pieces.map { $0.split(whereSeparator: \.isWhitespace).count }
        if shows, let first = pieces.first { onCaption?(LiveCaption(text: first)) }
        line.show?()
        let cue: @Sendable (SpeechCue) -> Void = { [weak self] cue in
            Task { @MainActor in
                guard let self, self.turn == id, self.speaking != nil, shows else { return }
                // The Mac's own voice counts words from the start of the reply, the natural one from the start of a piece.
                var piece = cue.stepIndex, word = cue.wordOffset ?? 0
                while piece < sizes.count - 1, word >= sizes[piece] { word -= sizes[piece]; piece += 1 }
                guard pieces.indices.contains(piece) else { return }
                self.onCaption?(LiveCaption(text: pieces[piece], spoken: word + 1))
            }
        }
        try? await engine.speak(text: line.text, preset: .systemAuto, speed: speed, languageCode: nil, onWordCue: cue)
        if turn == id, shows, speaking != nil { onCaption?(nil) }
    }

    /// Plays what the model says in its own voice. `show` gets all the words of this reply so far.
    func play(_ speech: LiveSpeech, show: (String) -> Void) {
        defer { if speech.isLast, stream == nil { streamed = "" } }
        guard isOn else {
            streamed += speech.text
            if !speech.text.isEmpty { show(streamed) }
            return
        }
        if stream == nil {
            guard !speech.audio.isEmpty || !speech.text.isEmpty else { return }
            if speaking != nil { stop() }
            stream = SpeechStream(volume: RotWindowPolicy.isHeadless ? 0 : 1)
            streamed = ""
            streamEnded = false
            said = isNear && !isSpeaking ? said : ""
            turn += 1
            follow(turn)
            onChange?()
        }
        do {
            if !speech.audio.isEmpty { try stream?.add(speech.audio) }
        } catch {
            // No loudspeaker to play it on. The words are still shown.
            streamEnded = true
        }
        streamed += speech.text
        said += speech.text
        if speech.isLast { streamEnded = true }
        if !speech.text.isEmpty { show(streamed) }
    }

    /// Lights up the caption in step with the sound, and notices when it is over.
    private func follow(_ id: Int) {
        Task { [weak self] in
            var last: LiveCaption?
            while let self, self.turn == id, let stream = self.stream {
                // Without an end mark, a long enough silence is one.
                if stream.isDrained, self.streamEnded || stream.changedAt.duration(to: .now) > .milliseconds(1500) {
                    self.endStream()
                    self.onChange?()
                    return
                }
                let pieces = NaturalTTSEngine.pieces(of: self.streamed)
                let sizes = pieces.map { $0.split(whereSeparator: \.isWhitespace).count }
                var word = Int(stream.progress * Double(sizes.reduce(0, +))), piece = 0
                while piece < sizes.count - 1, word >= sizes[piece] { word -= sizes[piece]; piece += 1 }
                let caption = pieces.indices.contains(piece) ? LiveCaption(text: pieces[piece], spoken: word) : nil
                if caption != last { self.onCaption?(caption); last = caption }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func endStream() {
        stream?.stop()
        stream = nil
        streamed = ""
        endedAt = .now
        onCaption?(nil)
    }

    func stop() {
        waiting = []
        streamed = ""
        if stream != nil {
            endStream()
            if speaking == nil { onChange?() }
        }
        guard let speaking else { return }
        speaking.cancel()
        self.speaking = nil
        endedAt = .now
        engine.stopImmediate()
        onCaption?(nil)
        onChange?()
    }

    /// What the user has said so far, without anything the microphone picked up from Rot.
    func userWords(_ heard: String, isFinal: Bool) -> String {
        if isNear { overlapped = true }
        defer { if isFinal { overlapped = false } }
        return overlapped ? OwnVoiceFilter.userWords(in: heard, spoken: SpeechTextNormalizer.sanitizeForSpeech(said)) : heard
    }
}
