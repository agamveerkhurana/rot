import Foundation

/// Where the live session is. The status pill shows exactly one of these.
public enum LivePhase: String, Equatable, Sendable {
    case listening, thinking, working, speaking, paused, confirming, muted

    public var title: String {
        switch self {
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .working: "Working"
        case .speaking: "Speaking"
        case .paused: "Paused"
        case .confirming: "Review"
        case .muted: "Type to Rot"
        }
    }
}

/// How a reply bubble is drawn. The user can ask for it to change ("make that bigger and red").
public struct LiveTextStyle: Equatable, Sendable {
    public var scale: Double
    public var color: String?
    public var background: String?

    public init(scale: Double = 1, color: String? = nil, background: String? = nil) {
        self.scale = scale.isFinite ? min(3, max(0.7, scale)) : 1
        self.color = color
        self.background = background
    }
}

/// The model that answers in a live session. The user picks one.
public enum LiveBrain: String, Codable, CaseIterable, Sendable, Identifiable {
    case claude, codex, gemini
    public var id: String { rawValue }
}

/// A piece of a reply from a model that speaks for itself: 16-bit mono sound at 24 kHz and the words in it.
public struct LiveSpeech: Equatable, Sendable {
    public static let sampleRate = 24_000.0
    public let text: String
    public let audio: Data
    /// Nothing more is said in this reply.
    public let isLast: Bool

    public init(text: String = "", audio: Data = Data(), isLast: Bool = false) {
        self.text = text
        self.audio = audio
        self.isLast = isLast
    }
}

/// One line of the model's reply. Each is carried out as soon as its line is complete, before the reply ends.
/// Coordinates are pixels in the picture that was sent, or 0 to 1000 across it for a model that `usesGrid`. Top-left origin.
public enum LiveCommand: Equatable, Sendable {
    case say(String, LiveTextStyle)
    /// Said by the model in its own voice.
    case speech(LiveSpeech)
    /// A card left on the screen, beside whatever it describes.
    case note(String, at: [Double]?)
    case mark(DrawMarkKind, at: [Double]?, rect: [Double]?, to: [Double]?, points: [[Double]]?, label: String?)
    case clear
    /// One mouse, keyboard or app step. The arguments are checked by Drive before anything happens.
    case step([String: JSONValue])
    /// Designs a 3D object, or changes the one on screen.
    case model3D(String)
    case modelView(ModelView)
    /// The request is finished. Without it, the model wants another look after its steps.
    case done
    /// The speech was not meant for Rot.
    case ignore
}

public struct LiveModelTurn: Equatable, Sendable {
    public let text: String
    public let jpeg: Data?

    public init(text: String, jpeg: Data? = nil) {
        self.text = text
        self.jpeg = jpeg
    }
}

/// A model that stays running and remembers the session.
public protocol LiveModelStreaming: Sendable {
    /// Its coordinates run from 0 to 1000 across and down the picture instead of in pixels.
    var usesGrid: Bool { get }
    func warmUp() async
    /// Commands arrive while the reply is still being written. Ends when the reply ends.
    func send(_ turn: LiveModelTurn) async -> AsyncThrowingStream<LiveCommand, any Error>
    /// Stops the current reply. What was said so far stays in the model's memory.
    func interrupt() async
    func end() async
}

public extension LiveModelStreaming {
    var usesGrid: Bool { false }
}
