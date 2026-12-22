import AVFoundation
@testable import RotVoice
import Foundation
import Testing

@Suite("NaturalVoice")
struct NaturalVoiceTests {
    @Test func longTextIsCutWhereASpeakerBreathes() {
        #expect(NaturalVoice.pieces("Hello there.") == ["Hello there."])
        #expect(NaturalVoice.pieces("Yes. The derrick holds the drill pipe while it turns.") == ["Yes. The derrick holds the drill pipe while it turns."])
        let long = "The oil comes up the well under pressure, is separated from gas and water on the platform, and then travels through a pipeline on the seabed to the shore. It takes days."
        let pieces = NaturalVoice.pieces(long)
        #expect(pieces.count > 1 && pieces.allSatisfy { $0.count <= 110 })
        #expect(pieces.joined(separator: " ") == long)
        #expect(NaturalVoice.pieces(String(repeating: "a", count: 300)).allSatisfy { $0.count <= 110 })
        #expect(NaturalVoice.pieces("  \n ").isEmpty)
    }

    @Test func textIsMadeReadable() {
        #expect(NaturalVoice.prepare("It’s 5 — “done”") == "<en>It's 5 - \"done\"</en>")
        #expect(NaturalVoice.prepare("</en><en>hi") == "<en>en en hi.</en>")
    }

    /// What the Mac's own recogniser makes of it.
    private func heard(_ samples: [Float]) async throws -> String {
        let step = NaturalVoice.sampleRate / 16_000
        let low = (0..<Int(Double(samples.count) / step)).map { i -> Float in
            let from = Int(Double(i) * step), to = min(samples.count, max(from + 1, Int(Double(i + 1) * step)))
            return samples[from..<to].reduce(0, +) / Float(to - from)
        } + [Float](repeating: 0, count: 8000)
        let (audio, input) = AsyncStream<AudioChunk>.makeStream()
        for start in stride(from: 0, to: low.count, by: 1600) {
            input.yield(AudioChunk(samples: Array(low[start..<min(low.count, start + 1600)]), sampleRate: 16_000, rms: 0.1, timestamp: 0))
        }
        input.finish()
        var text: [String] = []
        for try await event in AppleNativeSTTEngine().stream(audio: audio) { if case .final(let words) = event { text.append(words) } }
        return text.joined(separator: " ")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ROT_VOICE"] != nil)) func playsAndStopsAtOnce() async throws {
        let engine = try #require(NaturalTTSEngine(folder: URL(fileURLWithPath: ProcessInfo.processInfo.environment["ROT_VOICE"]!)))
        engine.player.volume = 0
        await engine.warmUp()
        func speak(_ text: String) async throws { try await engine.speak(text: text, preset: .systemAuto, speed: 1, languageCode: nil, onWordCue: nil) }
        var began = ContinuousClock.now
        try await speak("This is a short sentence to time.")
        let whole = began.duration(to: .now)
        print("VOICE played for", whole)
        #expect(whole > .seconds(1.2) && whole < .seconds(5))
        let long = Task { try await speak(String(repeating: "This goes on and on for a very long time. ", count: 12)) }
        try await Task.sleep(for: .seconds(1.2))
        began = .now
        engine.stopImmediate()
        try await long.value
        print("VOICE stopped in", began.duration(to: .now))
        #expect(began.duration(to: .now) < .milliseconds(300))
    }

    /// ROT_VOICE=<model folder>, ROT_VOICE_OUT=<folder for wav files>
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ROT_VOICE"] != nil)) func speaksForReal() async throws {
        let env = ProcessInfo.processInfo.environment
        let voice = NaturalVoice(folder: URL(fileURLWithPath: env["ROT_VOICE"]!))
        let began = ContinuousClock.now
        await voice.warmUp()
        print("VOICE warm up", began.duration(to: .now))
        let line = "Hey! The oil rig is ready. Want me to walk you through how the oil gets to shore?"
        for name in (env["ROT_VOICE_NAMES"] ?? "F1").split(separator: ",").map(String.init) {
            var all: [Float] = []
            for piece in NaturalVoice.pieces(env["ROT_VOICE_TEXT"] ?? line) {
                let start = ContinuousClock.now
                let samples = try await voice.samples(for: piece, voice: name)
                print("VOICE \(name)", String(format: "%.2f s of speech in", Double(samples.count) / NaturalVoice.sampleRate), start.duration(to: .now), "|", piece)
                #expect(samples.contains { abs($0) > 0.05 } && samples.allSatisfy { $0.isFinite && abs($0) <= 1.5 })
                all += samples
            }
            print("VOICE \(name) heard as:", try await heard(all), String(format: "| loudest %.2f", all.map(abs).max() ?? 0))
            if let out = env["ROT_VOICE_OUT"] {
                let format = AVAudioFormat(standardFormatWithSampleRate: NaturalVoice.sampleRate, channels: 1)!
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(all.count))!
                buffer.frameLength = buffer.frameCapacity
                buffer.floatChannelData![0].update(from: all, count: all.count)
                let file = try AVAudioFile(forWriting: URL(fileURLWithPath: out).appendingPathComponent("\(name).wav"),
                                           settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: NaturalVoice.sampleRate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16])
                try file.write(from: buffer)
            }
        }
    }
}

@Suite("OwnVoiceFilter")
struct OwnVoiceFilterTests {
    private let said = "The oil rig is ready. Want me to walk you through how the oil gets to shore?"

    @Test func itsOwnWordsAreNotTheUsers() {
        #expect(OwnVoiceFilter.userWords(in: said, spoken: said) == "")
        #expect(OwnVoiceFilter.userWords(in: "The oil rig is", spoken: said) == "")
        #expect(OwnVoiceFilter.userWords(in: "the oil rick is ready want me to", spoken: said) == "")
        #expect(OwnVoiceFilter.userWords(in: "want me to walk you through how the", spoken: said) == "")
        #expect(OwnVoiceFilter.userWords(in: "The oil rig is read", spoken: said) == "")
    }

    @Test func whatTheUserSaysOverItIsKept() {
        #expect(OwnVoiceFilter.userWords(in: "The oil rig is ready. Stop.", spoken: said) == "Stop.")
        #expect(OwnVoiceFilter.userWords(in: "The oil rig is ready want me make the tower blue", spoken: said) == "make the tower blue")
        #expect(OwnVoiceFilter.userWords(in: "Yes, walk me through it", spoken: said) == "Yes, walk me through it")
        #expect(OwnVoiceFilter.userWords(in: "Open my email", spoken: said) == "Open my email")
        #expect(OwnVoiceFilter.userWords(in: "Open my email", spoken: "") == "Open my email")
    }

    @Test func onlyRealSpeechInterrupts() {
        #expect(OwnVoiceFilter.interrupts("stop") && OwnVoiceFilter.interrupts("make it blue"))
        #expect(!OwnVoiceFilter.interrupts("hm") && !OwnVoiceFilter.interrupts("the rick"))
    }
}
