import Foundation
import RotCore

/// Plays a reply that a model speaks itself, while it is still arriving.
@MainActor
public final class SpeechStream {
    private let player = SpeechPlayer(rate: LiveSpeech.sampleRate, evens: false)
    private let turn: Int
    private var total = 0.0
    /// The first half of a sample whose second half has not arrived.
    private var odd: UInt8?
    public private(set) var changedAt = ContinuousClock.now

    /// A little silence first, so a slow moment on the network is not heard as a gap.
    private static let head = 0.12

    public init(volume: Float = 1) {
        player.volume = volume
        turn = player.begin()
    }

    public func add(_ pcm: Data) throws {
        changedAt = .now
        var bytes = odd.map { [$0] } ?? []
        bytes += pcm
        odd = bytes.count % 2 == 1 ? bytes.removeLast() : nil
        guard !bytes.isEmpty else { return }
        var samples = stride(from: 0, to: bytes.count, by: 2).map {
            Float(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) / 32768
        }
        total += Double(samples.count) / LiveSpeech.sampleRate
        if player.remaining == 0 { samples = [Float](repeating: 0, count: Int(Self.head * LiveSpeech.sampleRate)) + samples }
        _ = try player.add(samples, turn: turn)
    }

    public var isDrained: Bool { player.remaining == 0 }
    /// How much of what has arrived was heard, 0 to 1.
    public var progress: Double { total == 0 ? 0 : min(1, max(0, (total - player.remaining) / total)) }

    public func stop() { player.stop() }
}
