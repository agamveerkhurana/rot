import RotCore
import CoreGraphics
import Foundation

public enum RotVoiceModule {
    public static let version = "2.0.0"
}

public enum TranscriptEvent: Equatable, Sendable {
    case partial(String)
    case final(String)
}

public struct VoicePreset: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let languageCode: String
    public let qualityTier: QualityTier

    public enum QualityTier: String, Codable, Sendable {
        case standard
        case enhanced
        case premium
        case neural
    }

    public init(
        id: String,
        name: String,
        languageCode: String = "en-US",
        qualityTier: QualityTier = .enhanced
    ) {
        self.id = id
        self.name = name
        self.languageCode = languageCode
        self.qualityTier = qualityTier
    }

    public static let systemAuto = VoicePreset(
        id: "system.auto",
        name: "System Enhanced (Auto)",
        languageCode: "en-US",
        qualityTier: .enhanced
    )
}

public struct AudioChunk: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public let rms: Float
    public let timestamp: TimeInterval

    public init(samples: [Float], sampleRate: Double = 16_000, rms: Float = 0, timestamp: TimeInterval = 0) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.rms = rms
        self.timestamp = timestamp
    }
}

public enum MicPermissionStatus: String, Codable, Equatable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted
    /// System Settings reports granted, yet live capture failed (e.g. post-rebuild stale TCC).
    case staleGrant
}

public struct MicDiagnostic: Equatable, Sendable {
    public let status: MicPermissionStatus
    public let userMessage: String
    public let settingsURL: URL?

    public init(status: MicPermissionStatus, userMessage: String, settingsURL: URL?) {
        self.status = status
        self.userMessage = userMessage
        self.settingsURL = settingsURL
    }
}

public struct ModifierSet: OptionSet, Codable, Equatable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let control = ModifierSet(rawValue: 1 << 0)
    public static let option = ModifierSet(rawValue: 1 << 1)
    public static let shift = ModifierSet(rawValue: 1 << 2)
    public static let command = ModifierSet(rawValue: 1 << 3)
    public static let function = ModifierSet(rawValue: 1 << 4)

    public init(cgFlags: CGEventFlags) {
        var set: ModifierSet = []
        if cgFlags.contains(.maskControl) { set.insert(.control) }
        if cgFlags.contains(.maskAlternate) { set.insert(.option) }
        if cgFlags.contains(.maskShift) { set.insert(.shift) }
        if cgFlags.contains(.maskCommand) { set.insert(.command) }
        if cgFlags.contains(.maskSecondaryFn) { set.insert(.function) }
        self = set
    }
}

public struct HotkeyChord: Codable, Equatable, Sendable {
    public let modifiers: ModifierSet
    /// Optional non-modifier virtual keycode (e.g. 49 for Space). Nil for modifier-only chords.
    public let keyCode: UInt16?
    /// Optional explicit keycode match (e.g. 61 for Right Option only).
    public let specificKeyCodes: [UInt16]?
    /// True when the chord collides with typing unless a `.defaultTap` swallows it (e.g. Option+Space NBSP).
    public let requiresDefaultTapToSwallow: Bool

    public init(
        modifiers: ModifierSet,
        keyCode: UInt16? = nil,
        specificKeyCodes: [UInt16]? = nil,
        requiresDefaultTapToSwallow: Bool = false
    ) {
        self.modifiers = modifiers
        self.keyCode = keyCode
        self.specificKeyCodes = specificKeyCodes
        self.requiresDefaultTapToSwallow = requiresDefaultTapToSwallow
    }
}

public struct HotkeyProfile: Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let askPTT: HotkeyChord
    public let textDoubleTap: HotkeyChord
    public let dictatePTT: HotkeyChord
    public let armingDebounceMs: Int

    public init(
        id: String,
        displayName: String,
        askPTT: HotkeyChord,
        textDoubleTap: HotkeyChord,
        dictatePTT: HotkeyChord,
        armingDebounceMs: Int = 120
    ) {
        self.id = id
        self.displayName = displayName
        self.askPTT = askPTT
        self.textDoubleTap = textDoubleTap
        self.dictatePTT = dictatePTT
        self.armingDebounceMs = max(0, armingDebounceMs)
    }

    public static let standard = HotkeyProfile(
        id: "standard",
        displayName: "Standard (Ctrl+Option / Double Ctrl / Ctrl+Fn)",
        askPTT: HotkeyChord(modifiers: [.control, .option]),
        textDoubleTap: HotkeyChord(modifiers: [.control], specificKeyCodes: [59, 62]),
        dictatePTT: HotkeyChord(modifiers: [.control, .function]),
        armingDebounceMs: 120
    )

    /// For people whose Control+Option is taken by another app.
    /// Avoids browser/IDE-colliding `Ctrl+Shift`; `Option+Space` NBSP is swallowed when AX is granted.
    public static let optionSpace = HotkeyProfile(
        id: "option_space",
        displayName: "Option+Space (Option+Space / Double Cmd / Right Option)",
        askPTT: HotkeyChord(modifiers: [.option], keyCode: 49, requiresDefaultTapToSwallow: true),
        textDoubleTap: HotkeyChord(modifiers: [.command], specificKeyCodes: [54, 55]),
        dictatePTT: HotkeyChord(modifiers: [.option], specificKeyCodes: [61]),
        armingDebounceMs: 120
    )

    public static let controlSpace = HotkeyProfile(
        id: "control_space",
        displayName: "Control+Space (Control+Space / Double Cmd / Right Option)",
        askPTT: HotkeyChord(modifiers: [.control], keyCode: 49, requiresDefaultTapToSwallow: true),
        textDoubleTap: HotkeyChord(modifiers: [.command], specificKeyCodes: [54, 55]),
        dictatePTT: HotkeyChord(modifiers: [.option], specificKeyCodes: [61]),
        armingDebounceMs: 120
    )

    /// Alternative Fn-first coexistence preset requiring zero Space interception.
    public static let fnCoexistence = HotkeyProfile(
        id: "fn_coexistence",
        displayName: "Fn Coexistence (Option+Fn / Double Option / Right Option)",
        askPTT: HotkeyChord(modifiers: [.option, .function]),
        textDoubleTap: HotkeyChord(modifiers: [.option], specificKeyCodes: [58, 61]),
        dictatePTT: HotkeyChord(modifiers: [.option], specificKeyCodes: [61]),
        armingDebounceMs: 120
    )
}

public enum HotkeyEvent: Equatable, Sendable {
    case askArming
    case askArmCancelled
    case askPressed
    case askReleased
    case askHandsFreeToggle
    case dictatePressed
    case dictateReleased
    case dictateHandsFreeToggle
    case textMode
    case escapePressed
    /// The ask chord pressed and let go before it armed: a toggle.
    case askTapped
    case escapeDoublePressed
}

public enum DriveInterruptEvent: Equatable, Sendable {
    case escape
    /// Control–Option–Escape: end the run, not just pause it.
    case emergencyStop
    case userKey
    case mouseClick(CGPoint)
    case scroll(deltaY: Double)
    case mouseNudge(distancePoints: Double, location: CGPoint)
    case secureInputEnabled
    case tapDisabled
}

public enum InterceptorKeyEventKind: Equatable, Sendable {
    case flagsChanged
    case keyDown
    case keyUp
    case mouseDown
    case mouseMoved
    case scrollWheel
    case tapDisabled
}

public struct RawInputEvent: Equatable, Sendable {
    public let kind: InterceptorKeyEventKind
    public let keyCode: UInt16
    public let modifiers: ModifierSet
    public let location: CGPoint
    public let scrollDeltaY: Double
    public let timestampSeconds: TimeInterval
    public let isSynthetic: Bool
    public let secureInputActive: Bool

    public init(
        kind: InterceptorKeyEventKind,
        keyCode: UInt16 = 0,
        modifiers: ModifierSet = [],
        location: CGPoint = .zero,
        scrollDeltaY: Double = 0,
        timestampSeconds: TimeInterval,
        isSynthetic: Bool = false,
        secureInputActive: Bool = false
    ) {
        self.kind = kind
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.location = location
        self.scrollDeltaY = scrollDeltaY
        self.timestampSeconds = timestampSeconds
        self.isSynthetic = isSynthetic
        self.secureInputActive = secureInputActive
    }
}

public extension STTEngine {
    func checkAvailability(locale: Locale) async throws {}
}

public protocol STTEngine: Sendable {
    func checkAvailability(locale: Locale) async throws
    var id: String { get }
    var isLocal: Bool { get }
    func stream(
        audio: AsyncStream<AudioChunk>,
        locale: Locale,
        keyterms: [String]
    ) -> AsyncThrowingStream<TranscriptEvent, Error>
}

public protocol TTSEngine: Sendable {
    var id: String { get }
    var isLocal: Bool { get }
    func speak(
        text: String,
        preset: VoicePreset,
        speed: Double,
        languageCode: String?,
        onWordCue: (@Sendable (SpeechCue) -> Void)?
    ) async throws
    func stopImmediate()
}

public struct LocalVoicePackDescriptor: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let estimatedBytes: Int64
    public let summary: String
    public let installed: Bool

    public init(id: String, name: String, estimatedBytes: Int64, summary: String, installed: Bool = false) {
        self.id = id
        self.name = name
        self.estimatedBytes = estimatedBytes
        self.summary = summary
        self.installed = installed
    }

    public static let parakeetAndKokoro = LocalVoicePackDescriptor(
        id: "parakeet-tdt-0.6b-v3+kokoro-82m",
        name: "Parakeet-TDT-0.6B-v3 + Kokoro-82M (CoreML/ANE)",
        estimatedBytes: 850_000_000,
        summary: "Optional offline neural ASR & TTS pack (~750-900 MB). Never bundled or auto-downloaded."
    )
}

/// Extension hook for future opt-in local CoreML voice packs (not bundled by default per C6).
public protocol LocalVoicePackProvider: Sendable {
    var descriptor: LocalVoicePackDescriptor { get }
    func isInstalled() async -> Bool
    func makeSTTEngine() async throws -> any STTEngine
    func makeTTSEngine() async throws -> any TTSEngine
}

public protocol AudioCapturing: Sendable {
    var isRunning: Bool { get async }
    func checkPermission() async -> MicDiagnostic
    func requestPermission() async -> MicDiagnostic
    func startCapture(enableVoiceProcessing: Bool) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>)
    func stopCapture() async
}
