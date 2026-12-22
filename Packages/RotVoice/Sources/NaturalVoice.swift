import AVFoundation
import RotCore
import RotPlatform
import CoreML
import Foundation

/// Supertonic 3 (Supertone, OpenRAIL-M): text to 44.1 kHz speech on this Mac, run directly with Core ML.
/// The files come from huggingface.co/FluidInference/supertonic-3-coreml. Scripts/get-voice.sh downloads them.
public actor NaturalVoice {
    public static let voices = ["F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5"]
    public static let sampleRate = 44_100.0

    /// The models take this many characters at once, tags included.
    static let window = 128
    private static let tick = 512 * 6, channels = 144, shortest = 17

    private struct Loaded {
        let duration: MLModel, text: MLModel, vector: MLModel, vocoder: MLModel
        let index: [Int32]
    }
    private struct Style { let speech: MLMultiArray, duration: MLMultiArray }

    private let folder: URL
    private var loaded: Loaded?
    private var styles: [String: Style] = [:]

    public init(folder: URL) { self.folder = folder }

    public static func isInstalled(in folder: URL) -> Bool {
        ["DurationPredictor_v2.mlmodelc/weights/weight.bin", "TextEncoder_v2.mlmodelc/weights/weight.bin",
         "VectorEstimator_v2_int8.mlmodelc/weights/weight.bin", "Vocoder.mlmodelc/weights/weight.bin",
         "unicode_indexer.json", "voice_styles/F1.json"]
            .allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// Loads the model and speaks one word to nobody, so the first reply doesn't wait.
    public func warmUp() async { _ = try? await samples(for: "Hello.", voice: "F1") }

    private func load() async throws -> Loaded {
        if let loaded { return loaded }
        func model(_ name: String) async throws -> MLModel {
            let setup = MLModelConfiguration()
            // Measured on an M4 Pro: a third of the GPU's time per step, and it loads in 0.1 s instead of 6.
            setup.computeUnits = .cpuOnly
            return try await MLModel.load(contentsOf: folder.appendingPathComponent(name + ".mlmodelc"), configuration: setup)
        }
        let index = try JSONDecoder().decode([Int32].self, from: Data(contentsOf: folder.appendingPathComponent("unicode_indexer.json")))
        let new = Loaded(duration: try await model("DurationPredictor_v2"), text: try await model("TextEncoder_v2"),
                         vector: try await model("VectorEstimator_v2_int8"), vocoder: try await model("Vocoder"), index: index)
        loaded = new
        return new
    }

    private func style(_ name: String) throws -> Style {
        if let style = styles[name] { return style }
        struct Table: Decodable { let data: [[[Float]]] }
        struct File: Decodable { let style_ttl: Table, style_dp: Table }
        let name = Self.voices.contains(name) ? name : "F1"
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: folder.appendingPathComponent("voice_styles/\(name).json")))
        func array(_ table: Table) throws -> MLMultiArray {
            guard let rows = table.data.first, let width = rows.first?.count else { throw Self.broken }
            return try Self.array(rows.flatMap { $0 }, [1, rows.count, width])
        }
        let style = Style(speech: try array(file.style_ttl), duration: try array(file.style_dp))
        styles[name] = style
        return style
    }

    private static let broken = AppError(code: .voiceFailed, userMessage: "The voice model could not be used. Rot will use the Mac's own voice.")

    private static func array(_ values: [Float], _ shape: [Int]) throws -> MLMultiArray {
        guard values.count == shape.reduce(1, *) else { throw broken }
        let array = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .float32)
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in _ = target.update(fromContentsOf: values) }
        return array
    }

    private static func predict(_ model: MLModel, _ inputs: [String: MLMultiArray], _ output: String) throws -> MLMultiArray {
        guard let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
            .featureValue(for: output)?.multiArrayValue else { throw broken }
        return result
    }

    /// One piece of text, at most `window` characters long with its tags. Longer text goes through `pieces`.
    public func samples(for text: String, voice: String, speed: Double = 1, steps: Int = 8) async throws -> [Float] {
        let models = try await load(), style = try style(voice)
        let characters = Self.prepare(text).unicodeScalars.compactMap { scalar -> Int32? in
            let place = Int(scalar.value)
            return models.index.indices.contains(place) && models.index[place] >= 0 ? models.index[place] : nil
        }.prefix(Self.window)
        let ids = try MLMultiArray(shape: [1, NSNumber(value: Self.window)], dataType: .int32)
        ids.withUnsafeMutableBufferPointer(ofType: Int32.self) { target, _ in
            for i in target.indices { target[i] = i < characters.count ? characters[characters.startIndex + i] : 0 }
        }
        let mask = try Self.array((0..<Self.window).map { $0 < characters.count ? 1 : 0 }, [1, 1, Self.window])

        let seconds = try Self.predict(models.duration, ["text_ids": ids, "style_dp": style.duration, "text_mask": mask], "duration")[0].doubleValue
            / (1.05 * min(2, max(0.5, speed)))
        guard seconds.isFinite, seconds > 0, seconds < 60 else { throw Self.broken }
        let words = try Self.predict(models.text, ["text_ids": ids, "style_ttl": style.speech, "text_mask": mask], "text_emb")

        let count = Int(seconds * Self.sampleRate), ticks = (count + Self.tick - 1) / Self.tick
        let length = max(ticks, Self.shortest)
        var noise = [Float](repeating: 0, count: Self.channels * length)
        for channel in 0..<Self.channels { for i in 0..<ticks { noise[channel * length + i] = Self.gaussian() } }
        var sound = try Self.array(noise, [1, Self.channels, length])
        let soundMask = try Self.array((0..<length).map { $0 < ticks ? 1 : 0 }, [1, 1, length])
        let total = try Self.array([Float(steps)], [1])
        for step in 0..<steps {
            try Task.checkCancellation()
            sound = try Self.predict(models.vector, [
                "noisy_latent": sound, "text_emb": words, "style_ttl": style.speech, "latent_mask": soundMask,
                "text_mask": mask, "current_step": try Self.array([Float(step)], [1]), "total_step": total
            ], "denoised_latent")
        }
        let wave = try Self.predict(models.vocoder, ["latent": sound], "wav")
        return Self.floats(wave, limit: count)
    }

    private static func floats(_ array: MLMultiArray, limit: Int) -> [Float] {
        let count = min(limit, array.count)
        if array.dataType == .float32 {
            return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(count)) }
        }
        return (0..<count).map { array[$0].floatValue }
    }

    private static func gaussian() -> Float {
        let u = Float.random(in: Float.leastNonzeroMagnitude..<1), v = Float.random(in: 0..<1)
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }

    // MARK: - Text

    private static let swaps: [Character: String] = [
        "–": "-", "‑": "-", "—": "-", "_": " ", "“": "\"", "”": "\"", "‘": "'", "’": "'", "´": "'", "`": "'",
        "[": " ", "]": " ", "|": " ", "/": " ", "#": " ", "→": " ", "←": " ", "<": " ", ">": " "
    ]

    static func prepare(_ text: String) -> String {
        var plain = text.map { swaps[$0] ?? String($0) }.joined().decomposedStringWithCompatibilityMapping
        plain = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let last = plain.last, last.isLetter || last.isNumber { plain += "." }
        return "<en>\(plain)</en>"
    }

    /// Cuts text where a speaker would breathe: at sentences first, then commas, then words.
    public static func pieces(_ text: String, limit: Int = 110) -> [String] {
        func size(_ s: String) -> Int { s.decomposedStringWithCompatibilityMapping.unicodeScalars.count }
        func cut(_ text: String, after marks: Set<Character>) -> [String] {
            var parts: [String] = [], current = ""
            let all = Array(text)
            for (i, c) in all.enumerated() {
                current.append(c)
                if marks.contains(c), i + 1 == all.count || all[i + 1].isWhitespace { parts.append(current); current = "" }
            }
            return (parts + [current]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        func join(_ parts: [String]) -> [String] {
            parts.reduce(into: []) { out, part in
                if let last = out.last, size(last) + 1 + size(part) <= limit { out[out.count - 1] = last + " " + part } else { out.append(part) }
            }
        }
        func fit(_ part: String) -> [String] {
            if size(part) <= limit { return [part] }
            let clauses = cut(part, after: [",", ";", ":", "—", "–"])
            if clauses.count > 1 { return join(clauses.flatMap(fit)) }
            let words = part.split(separator: " ").flatMap { word -> [String] in
                stride(from: 0, to: word.count, by: limit).map { String(word.dropFirst($0).prefix(limit)) }
            }
            return join(words)
        }
        let sentences = text.split(whereSeparator: \.isNewline).flatMap { cut(String($0), after: [".", "!", "?", "…"]) }.flatMap(fit)
        // A very short sentence sounds rushed alone, so it shares a breath with the next one.
        return sentences.reduce(into: []) { out, part in
            if let last = out.last, size(last) < 30, size(last) + 1 + size(part) <= limit { out[out.count - 1] = last + " " + part } else { out.append(part) }
        }
    }
}
