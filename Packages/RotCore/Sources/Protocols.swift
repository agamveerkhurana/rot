import CoreGraphics
import Foundation

public enum ServiceHealth: Equatable, Sendable {
    case ready
    case degraded(String)
    case unavailable(String)
}

public enum JobState: String, Codable, CaseIterable, Sendable {
    case queued
    case running
    case pausedConfirm = "paused_confirm"
    case pausedUser = "paused_user"
    case succeeded
    case failed
    case cancelled
    case skipped

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled, .skipped: true
        case .queued, .running, .pausedConfirm, .pausedUser: false
        }
    }

    public func canTransition(to next: JobState) -> Bool {
        if self == next { return true }
        switch self {
        case .queued:
            return [.running, .pausedConfirm, .cancelled, .skipped, .failed].contains(next)
        case .running:
            return [.pausedConfirm, .pausedUser, .succeeded, .failed, .cancelled].contains(next)
        case .pausedConfirm, .pausedUser:
            return [.running, .cancelled, .failed, .skipped].contains(next)
        case .succeeded, .failed, .cancelled, .skipped:
            return false
        }
    }
}

public struct BrainTurnRequest: Sendable, Equatable {
    public let turnId: TurnID
    public let sessionId: String
    public let prompt: String
    public let screenContext: ScreenContextMode
    public let privacyMode: PrivacyMode
    public let frameEnvelope: CaptureEnvelope?
    public let imageData: Data?
    public let imageMimeType: String?
    public let attachedDocumentPaths: [String]
    /// Indexed file IDs and the content digests of the snapshots used for this question.
    public let documentRevisions: [String: String]
    public let contextSources: [String]
    public let skillId: String?
    public let driveEnabled: Bool
    /// Whether the desktop-control tool may be offered to the model at all (Settings → Routines & Drive).
    public let driveAvailable: Bool
    /// Fenced, untrusted context (ambient app, OCR, memory, documents). Never treated as instructions.
    public let contextBlock: String?
    /// Things found on the attached screen, most relevant first. Each model is given them in the units it answers in.
    public let screenElements: [GroundCandidate]
    /// Instructions from an installed skill the user picked explicitly.
    public let skillInstructions: String?

    public init(
        turnId: TurnID = .new(),
        sessionId: String,
        prompt: String,
        screenContext: ScreenContextMode,
        privacyMode: PrivacyMode,
        frameEnvelope: CaptureEnvelope? = nil,
        imageData: Data? = nil,
        imageMimeType: String? = nil,
        attachedDocumentPaths: [String] = [],
        documentRevisions: [String: String] = [:],
        contextSources: [String] = [],
        skillId: String? = nil,
        driveEnabled: Bool = false,
        driveAvailable: Bool = true,
        contextBlock: String? = nil,
        screenElements: [GroundCandidate] = [],
        skillInstructions: String? = nil
    ) {
        self.turnId = turnId
        self.sessionId = sessionId
        self.prompt = prompt
        self.screenContext = screenContext
        self.privacyMode = privacyMode
        self.frameEnvelope = frameEnvelope
        self.imageData = imageData
        self.imageMimeType = imageMimeType
        self.attachedDocumentPaths = attachedDocumentPaths
        self.documentRevisions = documentRevisions
        self.contextSources = contextSources
        self.skillId = skillId
        self.driveEnabled = BuildFeatures.drive && driveEnabled
        self.driveAvailable = BuildFeatures.drive && driveAvailable
        self.contextBlock = contextBlock
        self.screenElements = screenElements
        self.skillInstructions = skillInstructions
    }
}

public struct AssembledContext: Sendable, Equatable {
    public let activeAppBundleId: String?
    public let activeWindowTitle: String?
    public let selectedText: String?
    public let browserURL: String?
    public let fencedUntrustedContext: String
    public let tokenEstimate: Int
    public let includedSources: [String]
    public let redactedSensitiveApp: Bool

    public init(
        activeAppBundleId: String? = nil,
        activeWindowTitle: String? = nil,
        selectedText: String? = nil,
        browserURL: String? = nil,
        fencedUntrustedContext: String = "",
        tokenEstimate: Int = 0,
        includedSources: [String] = [],
        redactedSensitiveApp: Bool = false
    ) {
        self.activeAppBundleId = activeAppBundleId
        self.activeWindowTitle = activeWindowTitle
        self.selectedText = selectedText
        self.browserURL = browserURL
        self.fencedUntrustedContext = fencedUntrustedContext
        self.tokenEstimate = tokenEstimate
        self.includedSources = includedSources
        self.redactedSensitiveApp = redactedSensitiveApp
    }
}

public struct CapturedFrame: Sendable, Equatable {
    public let envelope: CaptureEnvelope
    public let jpegData: Data
    public let redacted: Bool
    public let ocrSummary: String?

    public init(envelope: CaptureEnvelope, jpegData: Data, redacted: Bool = false, ocrSummary: String? = nil) {
        self.envelope = envelope
        self.jpegData = jpegData
        self.redacted = redacted
        self.ocrSummary = ocrSummary
    }
}

public struct GroundCandidate: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let label: String
    public let point: NormalizedPoint
    public let rect: NormalizedRect?
    public let confidence: Double
    public let source: String

    public init(
        id: String = UUID().uuidString.lowercased(),
        label: String,
        point: NormalizedPoint,
        rect: NormalizedRect? = nil,
        confidence: Double,
        source: String
    ) {
        self.id = id
        self.label = label
        self.point = point
        self.rect = rect
        self.confidence = confidence
        self.source = source
    }
}

public enum VoiceMode: String, Codable, Sendable {
    case ask
    case dictate
    case command
}

public enum VoiceState: String, Codable, Sendable {
    case idle
    case arming
    case listening
    case transcribing
    case thinking
    case speaking
    case error
}

/// Active modal states governing global Escape / CGEvent tap priority (C3).
/// Passive overlay marks MUST remain `.none` so Escape is never stolen.
public enum InterceptorModalState: Int, Comparable, Sendable {
    case none = 0
    case focusedRotWindow = 1
    case consent = 2
    case thinkingOrSpeaking = 3
    case voiceOrDictation = 4
    case drive = 5

    public static func < (lhs: InterceptorModalState, rhs: InterceptorModalState) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct DriveRunSummary: Codable, Equatable, Sendable {
    public let runId: String
    public let state: JobState
    public let stepsExecuted: Int
    public let message: String

    public init(runId: String, state: JobState, stepsExecuted: Int, message: String) {
        self.runId = runId
        self.state = state
        self.stepsExecuted = stepsExecuted
        self.message = message
    }
}

public protocol BrainServicing: Sendable {
    func submitTurn(_ request: BrainTurnRequest) async throws -> TurnID
    func cancel(turnId: TurnID) async
    func health() async -> ServiceHealth
}

public protocol ContextServicing: Sendable {
    func assembleContext(query: String, screenContext: ScreenContextMode, budgetTokens: Int) async throws -> AssembledContext
    func isAppBlocked(bundleId: String) async -> Bool
}

public protocol VoiceServicing: Sendable {
    func startListening(mode: VoiceMode) async throws
    func stopListening() async
    func cancel() async
    func speak(text: String, turnId: TurnID) async
    func stopSpeaking() async
    var state: VoiceState { get async }
}

public protocol VisionServicing: Sendable {
    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame
    func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate]
}

public protocol DriveServicing: Sendable {
    func executeGoal(
        _ goal: String,
        consentHandler: @escaping @Sendable (ConsentRequest) async -> ConsentDecision
    ) async throws -> DriveRunSummary
    func pause(reason: String) async
    func resume() async
    func stop() async
}

public protocol InputIntercepting: Sendable {
    func setModalState(_ state: InterceptorModalState) async
    func registerEscapeHandler(_ handler: @escaping @Sendable () -> Void) async -> UUID
    func unregisterHandler(id: UUID) async
}
