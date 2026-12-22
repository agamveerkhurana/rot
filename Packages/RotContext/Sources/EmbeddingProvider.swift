import Foundation
import NaturalLanguage

/// Pluggable local/optional embedding generator. Default uses Apple's 0 MB `NLContextualEmbedding`
/// when assets are already available locally (never blocks launch downloading network assets).
public protocol EmbeddingProviding: Sendable {
    var modelId: String { get }
    var dimension: Int { get }
    func embed(_ text: String) async -> [Float]?
}

public enum VectorMath {
    public static func encode(_ vector: [Float]) -> Data {
        let copy = vector.map { $0.bitPattern.littleEndian }
        return copy.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func decode(_ data: Data, expectedDim: Int? = nil) -> [Float]? {
        let stride = MemoryLayout<UInt32>.size
        guard data.count >= stride, data.count % stride == 0 else { return nil }
        let count = data.count / stride
        if let expectedDim, count != expectedDim { return nil }
        var out = [Float]()
        out.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let bits = raw.loadUnaligned(fromByteOffset: i * stride, as: UInt32.self)
                out.append(Float(bitPattern: UInt32(littleEndian: bits)))
            }
        }
        return out
    }

    public static func normalize(_ vector: [Float]) -> [Float] {
        var sumSq: Double = 0
        for v in vector { sumSq += Double(v) * Double(v) }
        guard sumSq > 1e-12 else { return vector }
        let inv = Float(1.0 / sqrt(sumSq))
        return vector.map { $0 * inv }
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for i in 0..<a.count {
            let av = Double(a[i])
            let bv = Double(b[i])
            dot += av * bv
            normA += av * av
            normB += bv * bv
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-12 else { return 0 }
        return dot / denom
    }
}

/// Zero-download Apple built-in contextual embedding wrapper (mean-pooled token vectors).
/// Gracefully returns `nil` when assets are unavailable offline so FTS5 BM25 keeps full recall.
public actor AppleContextualEmbeddingProvider: EmbeddingProviding {
    public nonisolated let modelId: String
    public nonisolated let dimension: Int
    private let language: NLLanguage
    private var embedding: NLContextualEmbedding?
    private var initialized = false

    public init(language: NLLanguage = .english) {
        self.language = language
        self.modelId = "apple.nlcontextual.\(language.rawValue)"
        self.embedding = NLContextualEmbedding(language: language)
        self.dimension = embedding?.dimension ?? 512
    }

    public func embed(_ text: String) async -> [Float]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let embedding else { return nil }
        if !initialized {
            initialized = true
            guard embedding.hasAvailableAssets else {
                return nil
            }
            do {
                try embedding.load()
            } catch {
                return nil
            }
        }
        guard embedding.hasAvailableAssets else { return nil }
        guard let result = try? embedding.embeddingResult(for: String(trimmed.prefix(2000)), language: language) else {
            return nil
        }
        let dim = embedding.dimension
        guard dim > 0 else { return nil }
        var accum = [Double](repeating: 0, count: dim)
        var tokenCount = 0
        result.enumerateTokenVectors(in: result.string.startIndex..<result.string.endIndex) { vector, _ in
            guard vector.count == dim else { return true }
            for i in 0..<dim {
                accum[i] += vector[i]
            }
            tokenCount += 1
            return true
        }
        guard tokenCount > 0 else { return nil }
        let inv = 1.0 / Double(tokenCount)
        return VectorMath.normalize(accum.map { Float($0 * inv) })
    }
}

/// Lightweight deterministic no-op embedder used when semantic vectors are explicitly disabled.
public struct DisabledEmbeddingProvider: EmbeddingProviding {
    public let modelId = "disabled"
    public let dimension = 0
    public init() {}
    public func embed(_ text: String) async -> [Float]? { nil }
}
