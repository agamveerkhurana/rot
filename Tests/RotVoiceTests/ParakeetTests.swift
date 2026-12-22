@testable import RotVoice
import Foundation
import Testing

@Suite("Parakeet")
struct ParakeetTests {
    @Test func longSpeechIsCutInASilence() {
        var samples = [Float](repeating: 0.3, count: 224_000)
        for i in 190_000..<194_000 { samples[i] = 0 }
        #expect((190_000...194_000).contains(ParakeetSTTEngine.quietest(samples)))
        #expect(ParakeetSTTEngine(folder: URL(fileURLWithPath: "/nowhere")) == nil)
    }

    @Test func clockTimesAreWrittenAsClockTimes() {
        #expect(ParakeetSTTEngine.tidy("Due on Thursday at 4.30.") == "Due on Thursday at 4:30.")
        #expect(ParakeetSTTEngine.tidy("It rose from 4.30 percent by 2.50 million") == "It rose from 4.30 percent by 2.50 million")
    }

    private static let env = ProcessInfo.processInfo.environment
    private static let lines = [
        "Open my email and find the message from Priya about the budget.",
        "Can you summarise what's on my screen in three short points?",
        "Make me a 3D model of a bicycle and explain how the gears work.",
        "Scroll down a little, then click on the second link.",
        "Remind Siobhan that the quarterly report is due on Thursday at 4:30.",
        "Um, so I think we should, uh, move the meeting to next week.",
        "Search GitHub for Swift packages that use Core ML.",
        "The Kubernetes cluster ran out of memory again last night.",
        "No, not that one, the other window on the left.",
        "Write a reply saying thanks, I'll have a look tomorrow morning."
    ]

    private static func mistakes(_ heard: String, _ said: String) -> (Int, Int) {
        func list(_ s: String) -> [String] {
            s.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "three", with: "3")
                .split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init).filter { $0 != "um" && $0 != "uh" }
        }
        let a = list(heard), b = list(said)
        var row = Array(0...a.count)
        for (i, word) in b.enumerated() {
            var next = [i + 1]
            for j in a.indices { next.append(min(row[j] + (a[j] == word ? 0 : 1), row[j + 1] + 1, next[j] + 1)) }
            row = next
        }
        return (row[a.count], b.count)
    }

    static func low(_ samples: [Float]) -> [Float] {
        let step = NaturalVoice.sampleRate / 16_000
        return (0..<Int(Double(samples.count) / step)).map { i in
            let from = Int(Double(i) * step), to = min(samples.count, max(from + 1, Int(Double(i + 1) * step)))
            return samples[from..<to].reduce(0, +) / Float(to - from)
        }
    }

    /// ROT_VOICE=<Models folder>: both recognisers on the same spoken lines, clean and in noise.
    @Test(.enabled(if: env["ROT_MODELS"] != nil)) func againstTheBuiltInRecogniser() async throws {
        let models = URL(fileURLWithPath: Self.env["ROT_MODELS"]!)
        let voice = NaturalVoice(folder: models.appendingPathComponent("supertonic-3"))
        let parakeet = try #require(ParakeetSTTEngine(folder: models.appendingPathComponent("parakeet-redux")))
        try await parakeet.checkAvailability(locale: Locale(identifier: "en-US"))
        func hear(_ engine: any STTEngine, _ samples: [Float]) async throws -> (String, Double) {
            let (audio, input) = AsyncStream<AudioChunk>.makeStream()
            for start in stride(from: 0, to: samples.count, by: 1600) {
                let part = Array(samples[start..<min(samples.count, start + 1600)])
                input.yield(AudioChunk(samples: part, sampleRate: 16_000, rms: (part.reduce(0) { $0 + $1 * $1 } / Float(part.count)).squareRoot(), timestamp: 0))
            }
            input.finish()
            let began = ContinuousClock.now
            var text: [String] = []
            for try await event in engine.stream(audio: audio, locale: Locale(identifier: "en-US"), keyterms: []) { if case .final(let words) = event { text.append(words) } }
            return (text.joined(separator: " "), began.duration(to: .now) / .seconds(1))
        }
        for (label, noise, gain) in [("clean", Float(0), Float(1)), ("quiet voice", 0.0004, 0.08), ("noisy room", 0.03, 1), ("very noisy", 0.07, 1)] {
            var wrong = [0, 0], total = 0, time = [0.0, 0.0]
            for (i, line) in Self.lines.enumerated() {
                var sound: [Float] = [Float](repeating: 0, count: 6400)
                for piece in NaturalVoice.pieces(line) { sound += Self.low(try await voice.samples(for: piece, voice: NaturalVoice.voices[i % 10])) }
                sound += [Float](repeating: 0, count: 6400)
                var last = Float(0)
                sound = sound.map { last = last * 0.6 + Float.random(in: -1...1) * noise; return $0 * gain + last }
                for (n, engine) in ([AppleNativeSTTEngine(), parakeet] as [any STTEngine]).enumerated() {
                    let (heard, seconds) = try await hear(engine, sound)
                    let (bad, count) = Self.mistakes(heard, line)
                    wrong[n] += bad
                    time[n] += seconds
                    if n == 0 { total += count }
                    if bad > 0 { print("STT  ", label, n == 0 ? "Mac     " : "Parakeet", bad, "|", heard) }
                }
            }
            print(String(format: "STT ## %@: Mac %.1f%% wrong, Parakeet %.1f%% wrong; time %.2f s, %.2f s", label,
                         100 * Double(wrong[0]) / Double(total), 100 * Double(wrong[1]) / Double(total), time[0], time[1]))
        }
    }

    /// The words lit up on screen against when they are really heard.
    @Test(.enabled(if: env["ROT_MODELS"] != nil)) func captionsKeepTime() async throws {
        let models = URL(fileURLWithPath: Self.env["ROT_MODELS"]!)
        let voice = NaturalVoice(folder: models.appendingPathComponent("supertonic-3")), ear = Parakeet(folder: models.appendingPathComponent("parakeet-redux"))
        var errors: [Double] = []
        for (i, line) in (Self.lines + ["It costs $42.50, about 15% less than last year. Shall I go on?"]).enumerated() {
            for piece in NaturalVoice.pieces(line) {
                let samples = try await voice.samples(for: piece, voice: NaturalVoice.voices[i % 10])
                let guess = WordTiming.starts(of: piece, in: samples, rate: NaturalVoice.sampleRate)
                let heard = try await ear.words(in: Self.low(samples))
                let said = piece.split(separator: " ").map(String.init)
                guard heard.count == said.count else { continue }
                errors += zip(guess, heard).map { $0 - $1.start }
            }
        }
        let size = errors.map(abs).sorted()
        print(String(format: "STT ## captions: %d words, usually %.2f s off, 90%% within %.2f s, worst %.2f s, on average %+.2f s", size.count, size[size.count / 2],
                     size[size.count * 9 / 10], size.last ?? 0, errors.reduce(0, +) / Double(errors.count)))
        #expect(size[size.count * 9 / 10] < 0.45)
    }

    @Test func wordsWaitForThePause() {
        // Half a second of sound, then silence, half a second of sound.
        let sound = (0..<8000).map { sin(Float($0)) * 0.5 }
        let starts = WordTiming.starts(of: "hello, there", in: sound + [Float](repeating: 0, count: 6_000) + sound, rate: 16_000)
        #expect(starts.count == 2 && starts[0] < 0.05 && starts[1] > 0.8)
        #expect(WordTiming.starts(of: "a b", in: [], rate: 16_000) == [0, 0])
    }
}
