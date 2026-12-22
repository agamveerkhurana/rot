import AVFoundation
import RotCore
import RotPlatform
import Foundation
import os

/// Speaks with the natural voice, and with the Mac's own voice if that ever fails.
public final class NaturalTTSEngine: TTSEngine, @unchecked Sendable {
    public let id = "supertonic.3"
    public let isLocal = true

    private let voice: NaturalVoice
    private let fallback: any TTSEngine
    let player = SpeechPlayer()
    private let chosen = OSAllocatedUnfairLock(initialState: "F1")
    private let logger = DiagnosticLogger(category: "natural-voice")

    /// Nil when the model has not been downloaded.
    public init?(folder: URL, fallback: any TTSEngine = AppleEnhancedTTSEngine()) {
        guard NaturalVoice.isInstalled(in: folder) else { return nil }
        voice = NaturalVoice(folder: folder)
        self.fallback = fallback
    }

    /// The voice used unless one is asked for by name.
    public var voiceName: String {
        get { chosen.withLock { $0 } }
        set { chosen.withLock { $0 = newValue } }
    }

    /// The breaths a reply is spoken in. Captions show one at a time.
    public static func pieces(of text: String) -> [String] { NaturalVoice.pieces(SpeechTextNormalizer.sanitizeForSpeech(text)) }

    public func warmUp() async { await voice.warmUp() }

    public func speak(text: String, preset: VoicePreset, speed: Double, languageCode: String?,
                      onWordCue: (@Sendable (SpeechCue) -> Void)?) async throws {
        let pieces = Self.pieces(of: text)
        guard !pieces.isEmpty else { return }
        let name = NaturalVoice.voices.contains(preset.id) ? preset.id : voiceName
        let turn = player.begin()
        var started = false, cues: [Task<Void, Never>] = []
        defer { cues.forEach { $0.cancel() } }
        do {
            try await withTaskCancellationHandler {
                for (index, piece) in pieces.enumerated() {
                    let samples = try await voice.samples(for: piece, voice: name, speed: speed)
                    guard let begins = try player.add(samples, turn: turn) else { return }
                    started = true
                    guard let onWordCue else { continue }
                    let starts = WordTiming.starts(of: piece, in: samples, rate: NaturalVoice.sampleRate)
                    cues.append(Task {
                        for (word, start) in starts.enumerated() {
                            try? await Task.sleep(for: .seconds(max(0, begins + start - ProcessInfo.processInfo.systemUptime)))
                            guard !Task.isCancelled else { return }
                            onWordCue(SpeechCue(stepIndex: index, wordOffset: word, action: "word"))
                        }
                    })
                }
                await player.finish(turn)
            } onCancel: { player.stop(turn) }
        } catch is CancellationError {
            player.stop(turn)
        } catch {
            logger.warning("speech_failed", detail: String(describing: type(of: error)))
            player.stop(turn)
            // Half a sentence in one voice and all of it again in another would be worse than stopping.
            guard !started, !Task.isCancelled else { return }
            try await fallback.speak(text: text, preset: .systemAuto, speed: speed, languageCode: languageCode, onWordCue: onWordCue)
        }
    }

    public func stopImmediate() {
        player.stop()
        fallback.stopImmediate()
    }
}

/// Plays speech as it is made. Every `begin` silences what came before it.
final class SpeechPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private let rate: Double
    /// Brings every piece to the same loudness. Wrong for sound that arrives in slivers.
    private let evens: Bool
    private let format: AVAudioFormat
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var turn = 0
    /// Zero in tests, so they run silently.
    var volume: Float = 1
    private var endsAt = 0.0

    init(rate: Double = NaturalVoice.sampleRate, evens: Bool = true) {
        self.rate = rate
        self.evens = evens
        format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    }

    /// Seconds of sound still to be heard.
    var remaining: Double { lock.withLock { max(0, endsAt - ProcessInfo.processInfo.systemUptime) } }

    func begin() -> Int {
        stop()
        return lock.withLock { turn }
    }

    /// When these samples will be heard, in system uptime. Nil when this turn is over.
    func add(_ samples: [Float], turn: Int) throws -> Double? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count))) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let peak = samples.reduce(Float(0.001)) { max($0, abs($1)) }, gain = evens ? min(2.2, 0.75 / peak) : 1
        for i in samples.indices { buffer.floatChannelData![0][i] = samples[i] * gain }
        return try lock.withLock {
            guard turn == self.turn else { return nil }
            // The engine stops by itself when headphones come or go. A new one follows the new output.
            if engine?.isRunning != true {
                let engine = AVAudioEngine(), node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: format)
                engine.mainMixerNode.outputVolume = volume
                try engine.start()
                node.play()
                (self.engine, self.node) = (engine, node)
                endsAt = 0
            }
            node?.scheduleBuffer(buffer)
            // Bluetooth headphones play a good moment later than the Mac thinks.
            let begins = max(endsAt, ProcessInfo.processInfo.systemUptime + 0.02 + (engine?.outputNode.presentationLatency ?? 0))
            endsAt = begins + Double(samples.count) / rate
            return begins
        }
    }

    /// Waits until everything added has been heard, or the turn is over.
    func finish(_ turn: Int) async {
        while !Task.isCancelled, lock.withLock({ turn == self.turn && ProcessInfo.processInfo.systemUptime < endsAt }) {
            try? await Task.sleep(for: .milliseconds(30))
        }
        stop(turn)
    }

    func stop(_ turn: Int? = nil) {
        let old = lock.withLock { () -> (AVAudioEngine?, AVAudioPlayerNode?) in
            if let turn, turn != self.turn { return (nil, nil) }
            self.turn += 1
            defer { (engine, node) = (nil, nil) }
            return (engine, node)
        }
        old.1?.stop()
        old.0?.stop()
    }
}

/// With an open microphone Rot hears itself. This takes its own words out of what was heard and leaves the user's.
public enum OwnVoiceFilter {
    static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'").split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    /// The part of `heard` that is not Rot saying `spoken`. Empty when all of it is.
    public static func userWords(in heard: String, spoken: String) -> String {
        let pieces = heard.split(whereSeparator: \.isWhitespace).map(String.init)
        // One written word can be several spoken ones, so both are counted.
        let counted = pieces.enumerated().flatMap { place, piece in words(piece).map { (place, $0) } }
        let own = words(spoken)
        guard !counted.isEmpty, !own.isEmpty else { return heard }
        // Common words turn up in anyone's sentence. Two in a row as Rot said them are its own.
        let pairs = Set(zip(own, own.dropFirst()).map { "\($0) \($1)" })
        // How many of the first n heard words follow the spoken ones in order.
        var row = [Int](repeating: 0, count: own.count + 1)
        var best = 0
        for (n, entry) in counted.enumerated() {
            var next = row
            for i in own.indices { next[i + 1] = own[i] == entry.1 ? row[i] + 1 : max(row[i + 1], next[i]) }
            row = next
            let matched = row[own.count], length = n + 1
            let enough = length >= 3 || length == counted.count
            // The recogniser mishears a word here and there, mostly when it comes from a loudspeaker.
            let follows = n == 0 ? own.contains(entry.1) : pairs.contains("\(counted[n - 1].1) \(entry.1)")
            if enough, follows, Double(matched) >= 0.8 * Double(length) { best = entry.0 + 1 }
        }
        let rest = pieces[best...]
        // A last word cut off or misheard is not somebody else talking.
        if best > 0, rest.count == 1, !stops.contains(words(rest.joined()).first ?? "") { return "" }
        return rest.joined(separator: " ")
    }

    private static let stops: Set<String> = ["stop", "wait", "no", "cancel", "rot"]

    /// Whether these words, heard while Rot talks, are someone wanting the floor.
    public static func interrupts(_ words: String) -> Bool {
        let list = Self.words(words)
        return list.count >= 3 || list.contains(where: stops.contains)
    }
}
