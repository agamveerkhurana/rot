import RotCore
import RotPlatform
import CoreML
import Foundation

/// Parakeet Redux (NVIDIA and moondream, CC BY 4.0): speech to punctuated text on this Mac, run directly with Core ML.
/// The files come from huggingface.co/FluidInference/parakeet-redux-coreml. Scripts/get-voice.sh downloads them.
public actor Parakeet {
    /// The model hears at most this much at once.
    static let window = 240_000
    private static let blank = 8192, frame = 0.08

    public struct Word: Equatable, Sendable {
        public var text: String
        /// Seconds from the start of the audio.
        public let start: Double
    }

    private struct Loaded { let mel: MLModel, encoder: MLModel, decoder: MLModel, joint: MLModel, pieces: [String] }
    private let folder: URL
    private var loaded: Loaded?

    public init(folder: URL) { self.folder = folder }

    public static func isInstalled(in folder: URL) -> Bool {
        ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"].map { $0 + ".mlmodelc/weights/weight.bin" }.appending("parakeet_vocab.json")
            .allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    private static let broken = AppError(code: .voiceFailed, userMessage: "The transcriber could not be used.")

    public func load() async throws { _ = try await models() }

    private func models() async throws -> Loaded {
        if let loaded { return loaded }
        func model(_ name: String) async throws -> MLModel {
            let setup = MLModelConfiguration()
            // Measured on an M4 Pro: 70 ms a window against 118 on the GPU, and no long first compile for the Neural Engine.
            setup.computeUnits = .cpuOnly
            return try await MLModel.load(contentsOf: folder.appendingPathComponent(name + ".mlmodelc"), configuration: setup)
        }
        let table = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: folder.appendingPathComponent("parakeet_vocab.json")))
        var pieces = [String](repeating: "", count: Self.blank)
        for (key, piece) in table { if let id = Int(key), pieces.indices.contains(id), !piece.hasPrefix("<") { pieces[id] = piece } }
        let new = Loaded(mel: try await model("Preprocessor"), encoder: try await model("Encoder"), decoder: try await model("Decoder"),
                         joint: try await model("JointDecisionv3"), pieces: pieces)
        loaded = new
        return new
    }

    private static func run(_ model: MLModel, _ inputs: [String: MLMultiArray]) throws -> any MLFeatureProvider {
        try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
    }

    private static func ints(_ value: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1], dataType: .int32)
        array[0] = NSNumber(value: value)
        return array
    }

    /// 16 kHz mono, at most 15 seconds.
    public func words(in samples: [Float]) async throws -> [Word] {
        guard samples.count >= 1600 else { return [] }
        let models = try await models()
        let count = min(samples.count, Self.window)
        let audio = try MLMultiArray(shape: [1, NSNumber(value: Self.window)], dataType: .float32)
        audio.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in
            target.update(repeating: 0)
            _ = target.update(fromContentsOf: samples.prefix(count))
        }
        let mel = try Self.run(models.mel, ["audio_signal": audio, "audio_length": Self.ints(count)])
        guard let features = mel.featureValue(for: "mel")?.multiArrayValue, let length = mel.featureValue(for: "mel_length")?.multiArrayValue
        else { throw Self.broken }
        let heard = try Self.run(models.encoder, ["mel": features, "mel_length": length])
        guard let encoded = heard.featureValue(for: "encoder")?.multiArrayValue, encoded.dataType == .float32,
              let frames = heard.featureValue(for: "encoder_length")?.multiArrayValue?[0].intValue else { throw Self.broken }

        let width = encoded.shape[1].intValue, across = encoded.strides[1].intValue, along = encoded.strides[2].intValue
        let step = try MLMultiArray(shape: [1, NSNumber(value: width), 1], dataType: .float32)
        let target = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let one = try Self.ints(1)
        var hidden = try MLMultiArray(shape: [2, 1, 640], dataType: .float32), cell = try MLMultiArray(shape: [2, 1, 640], dataType: .float32)
        for state in [hidden, cell] { state.withUnsafeMutableBufferPointer(ofType: Float.self) { values, _ in values.update(repeating: 0) } }

        func predict(_ token: Int) throws -> MLMultiArray {
            target[0] = NSNumber(value: token)
            let out = try Self.run(models.decoder, ["targets": target, "target_length": one, "h_in": hidden, "c_in": cell])
            guard let next = out.featureValue(for: "decoder")?.multiArrayValue, let h = out.featureValue(for: "h_out")?.multiArrayValue,
                  let c = out.featureValue(for: "c_out")?.multiArrayValue else { throw Self.broken }
            (hidden, cell) = (h, c)
            return next
        }

        var words: [Word] = []
        var prediction = try predict(Self.blank)
        var time = 0, still = 0
        while time < min(frames, encoded.shape[2].intValue) {
            encoded.withUnsafeBufferPointer(ofType: Float.self) { source in
                step.withUnsafeMutableBufferPointer(ofType: Float.self) { target, strides in
                    for i in 0..<width { target[i * strides[1]] = source[i * across + time * along] }
                }
            }
            let out = try Self.run(models.joint, ["encoder_step": step, "decoder_step": prediction])
            guard let token = out.featureValue(for: "token_id")?.multiArrayValue?[0].intValue,
                  let skip = out.featureValue(for: "duration")?.multiArrayValue?[0].intValue else { throw Self.broken }
            if token >= Self.blank {
                time += max(1, skip)
                still = 0
                continue
            }
            let piece = models.pieces.indices.contains(token) ? models.pieces[token] : ""
            if piece.first?.isWhitespace == true || piece.first == "▁" || words.isEmpty {
                words.append(Word(text: piece.trimmingCharacters(in: CharacterSet(charactersIn: " ▁")), start: Double(time) * Self.frame))
            } else {
                words[words.count - 1].text += piece
            }
            prediction = try predict(token)
            still = skip == 0 ? still + 1 : 0
            // Nothing says more than ten pieces in one instant.
            time += still >= 10 ? 1 : skip
            if still >= 10 { still = 0 }
        }
        return words.filter { !$0.text.isEmpty }
    }
}

private extension Array {
    func appending(_ element: Element) -> [Element] { self + [element] }
}

/// Live transcription with Parakeet: what it has so far, a few times a second, and a final version when the audio ends.
public final class ParakeetSTTEngine: STTEngine {
    public let id = "parakeet.redux"
    public let isLocal = true
    private let model: Parakeet

    /// Nil when the model has not been downloaded, or on a macOS that cannot run it.
    public init?(folder: URL) {
        guard #available(macOS 15.0, *), Parakeet.isInstalled(in: folder) else { return nil }
        model = Parakeet(folder: folder)
    }

    public func checkAvailability(locale: Locale) async throws { try await model.load() }

    public func stream(audio: AsyncStream<AudioChunk>, locale: Locale, keyterms: [String]) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { output in
            let work = Task { [model] in
                do {
                    var samples: [Float] = [], fresh = 0, loud = false, shown = ""
                    func text(_ part: [Float]) async throws -> String { Self.tidy(try await model.words(in: part).map(\.text).joined(separator: " ")) }
                    for await chunk in audio {
                        try Task.checkCancellation()
                        samples += chunk.samples
                        fresh += chunk.samples.count
                        if !loud {
                            let level = chunk.rms > 0 ? chunk.rms : (chunk.samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, chunk.samples.count))).squareRoot()
                            loud = level > 0.003
                        }
                        if samples.count >= Self.longest {
                            // Handed over at the quietest moment of the last seconds, so no word is cut in two.
                            let cut = Self.quietest(samples)
                            let words = loud ? try await text(Array(samples[..<cut])) : ""
                            if !words.isEmpty { output.yield(.final(words)) }
                            samples.removeFirst(cut)
                            (fresh, shown) = (samples.count, "")
                        } else if loud, fresh >= 8000 {
                            fresh = 0
                            let words = try await text(samples)
                            if words != shown { shown = words; output.yield(.partial(words)) }
                        }
                    }
                    try Task.checkCancellation()
                    let words = loud ? try await text(samples) : ""
                    if !words.isEmpty { output.yield(.final(words)) } else if !shown.isEmpty { output.yield(.partial("")) }
                    output.finish()
                } catch is CancellationError {
                    output.finish()
                } catch {
                    output.finish(throwing: error)
                }
            }
            output.onTermination = { _ in work.cancel() }
        }
    }

    /// It writes half past four as 4.30.
    static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)\b(at|by|until|till|from|before|after|around) (1?\d|2[0-3])\.([0-5]\d)\b(?!%|\.?\d| (?:percent|million|billion|dollars|pounds))"#,
                                  with: "$1 $2:$3", options: .regularExpression)
    }

    static let longest = 224_000

    static func quietest(_ samples: [Float]) -> Int {
        let size = 1600, from = max(0, samples.count - 80_000)
        var best = samples.count, level = Float.infinity
        for start in stride(from: from, to: samples.count - size, by: size / 2) {
            let energy = samples[start..<start + size].reduce(0) { $0 + $1 * $1 }
            if energy < level { (best, level) = (start + size / 2, energy) }
        }
        return best
    }
}
