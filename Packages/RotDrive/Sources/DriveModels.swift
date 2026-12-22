import CoreGraphics
import Foundation
import RotCore

public enum RotDriveModule {}

public enum DriveLayer: String, Codable, CaseIterable, Sendable {
    case app
    case ax
    case browser
    case pixel
}

public enum DriveExecutionStatus: String, Codable, Sendable {
    case ok
    case partial
    case error
    case interrupted
    case blocked
    case paused
}

public enum DriveMouseButton: String, Codable, Sendable {
    case left
    case right
    case middle
}

public enum DriveScrollUnit: String, Codable, Sendable {
    case pixel
    case line
}

public enum ModelSafetyDecision: String, Codable, Sendable {
    case allowed
    case requireConfirmation = "require_confirmation"
    case blocked
}

public struct SafetyCheck: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let code: String
    public let message: String

    public init(id: String, code: String, message: String) {
        self.id = id
        self.code = code
        self.message = message
    }
}

public struct AXElementSnapshot: Codable, Equatable, Sendable, Identifiable {
    public let ref: String
    public let role: String
    public let subrole: String?
    public let title: String
    public let label: String
    public let rect: NormalizedRect
    public let displayId: CGDirectDisplayID
    public let enabled: Bool
    public let focused: Bool
    public let isSecure: Bool
    public let supportedActions: [String]

    public var id: String { ref }

    public init(
        ref: String,
        role: String,
        subrole: String? = nil,
        title: String = "",
        label: String = "",
        rect: NormalizedRect,
        displayId: CGDirectDisplayID,
        enabled: Bool = true,
        focused: Bool = false,
        isSecure: Bool = false,
        supportedActions: [String] = []
    ) {
        self.ref = ref
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.rect = rect
        self.displayId = displayId
        self.enabled = enabled
        self.focused = focused
        self.isSecure = isSecure
        self.supportedActions = supportedActions
    }
}

public struct DriveActionProposal: Codable, Equatable, Sendable {
    public let action: DriveAction
    public let intent: String
    public let expectedEffect: String?
    public let layerHint: DriveLayer?
    public let safetyChecks: [SafetyCheck]
    public let modelSafetyDecision: ModelSafetyDecision
    public let confidence: Double?
    public let endPoint: NormalizedPoint?
    public let button: DriveMouseButton
    public let scrollUnit: DriveScrollUnit
    public let durationMs: Int
    public let zoomRect: NormalizedRect?
    public let targetRef: String?
    public let axMenuPath: [String]?
    public let shortcutName: String?
    public let targetURL: String?

    public init(
        action: DriveAction,
        intent: String,
        expectedEffect: String? = nil,
        layerHint: DriveLayer? = nil,
        safetyChecks: [SafetyCheck] = [],
        modelSafetyDecision: ModelSafetyDecision = .allowed,
        confidence: Double? = nil,
        endPoint: NormalizedPoint? = nil,
        button: DriveMouseButton = .left,
        scrollUnit: DriveScrollUnit = .pixel,
        durationMs: Int = 220,
        zoomRect: NormalizedRect? = nil,
        targetRef: String? = nil,
        axMenuPath: [String]? = nil,
        shortcutName: String? = nil,
        targetURL: String? = nil
    ) {
        self.action = action
        self.intent = intent
        self.expectedEffect = expectedEffect
        self.layerHint = layerHint
        self.safetyChecks = safetyChecks
        self.modelSafetyDecision = modelSafetyDecision
        self.confidence = confidence
        self.endPoint = endPoint
        self.button = button
        self.scrollUnit = scrollUnit
        self.durationMs = max(0, min(durationMs, 5_000))
        self.zoomRect = zoomRect
        self.targetRef = targetRef
        self.axMenuPath = axMenuPath
        self.shortcutName = shortcutName
        self.targetURL = targetURL
    }

    public var isZoomRequest: Bool {
        zoomRect != nil && action.metadata["zoom"] == "true"
    }
}

public struct DriveObservation: Equatable, Sendable {
    public let observationId: String
    public let stepIndex: Int
    public let executionStatus: DriveExecutionStatus
    public let errorCode: String?
    public let frontmostBundleId: String?
    public let windowTitle: String?
    public let urlOrigin: String?
    public let isSecureInput: Bool
    public let displayId: CGDirectDisplayID
    public let displayBoundsCG: CGRect
    public let backingScaleFactor: Double
    public let axElements: [AXElementSnapshot]
    public let screenHash: UInt64
    public let axHash: UInt64
    public let perceptualDelta: Double
    public let fencedUIText: String
    public let jpegData: Data?
    public let frameEnvelope: CaptureEnvelope?
    public let excludedRects: [NormalizedRect]
    public let capturedAt: Date

    public init(
        observationId: String = "obs_\(UUID().uuidString.lowercased().prefix(12))",
        stepIndex: Int,
        executionStatus: DriveExecutionStatus = .ok,
        errorCode: String? = nil,
        frontmostBundleId: String? = nil,
        windowTitle: String? = nil,
        urlOrigin: String? = nil,
        isSecureInput: Bool = false,
        displayId: CGDirectDisplayID,
        displayBoundsCG: CGRect,
        backingScaleFactor: Double = 2.0,
        axElements: [AXElementSnapshot] = [],
        screenHash: UInt64 = 0,
        axHash: UInt64 = 0,
        perceptualDelta: Double = 1.0,
        fencedUIText: String = "",
        jpegData: Data? = nil,
        frameEnvelope: CaptureEnvelope? = nil,
        excludedRects: [NormalizedRect] = [],
        capturedAt: Date = Date()
    ) {
        self.observationId = observationId
        self.stepIndex = stepIndex
        self.executionStatus = executionStatus
        self.errorCode = errorCode
        self.frontmostBundleId = frontmostBundleId
        self.windowTitle = windowTitle
        self.urlOrigin = urlOrigin
        self.isSecureInput = isSecureInput
        self.displayId = displayId
        self.displayBoundsCG = displayBoundsCG
        self.backingScaleFactor = max(1.0, backingScaleFactor)
        self.axElements = axElements
        self.screenHash = screenHash
        self.axHash = axHash
        self.perceptualDelta = perceptualDelta
        self.fencedUIText = fencedUIText
        self.jpegData = jpegData
        self.frameEnvelope = frameEnvelope
        self.excludedRects = excludedRects
        self.capturedAt = capturedAt
    }

    /// Rot's own panels move; a reused look takes where they are now.
    func excluding(_ rects: [NormalizedRect]) -> DriveObservation {
        DriveObservation(
            observationId: observationId, stepIndex: stepIndex, executionStatus: executionStatus, errorCode: errorCode,
            frontmostBundleId: frontmostBundleId, windowTitle: windowTitle, urlOrigin: urlOrigin, isSecureInput: isSecureInput,
            displayId: displayId, displayBoundsCG: displayBoundsCG, backingScaleFactor: backingScaleFactor,
            axElements: axElements, screenHash: screenHash, axHash: axHash, perceptualDelta: perceptualDelta,
            fencedUIText: fencedUIText, jpegData: jpegData, frameEnvelope: frameEnvelope, excludedRects: rects, capturedAt: capturedAt
        )
    }
}

public struct DriveTimelineEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let stepIndex: Int
    public let timestamp: Date
    public let layer: DriveLayer
    public let kind: DriveActionKind
    public let intent: String
    public let riskTier: RiskTier
    public let status: DriveExecutionStatus
    public let verified: Bool
    public let message: String
    public let undoAvailable: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        stepIndex: Int,
        timestamp: Date = Date(),
        layer: DriveLayer,
        kind: DriveActionKind,
        intent: String,
        riskTier: RiskTier,
        status: DriveExecutionStatus,
        verified: Bool,
        message: String,
        undoAvailable: Bool = false
    ) {
        self.id = id
        self.stepIndex = stepIndex
        self.timestamp = timestamp
        self.layer = layer
        self.kind = kind
        self.intent = intent
        self.riskTier = riskTier
        self.status = status
        self.verified = verified
        self.message = message
        self.undoAvailable = undoAvailable
    }
}

public enum CGEventPostDestination: String, Codable, Sendable {
    case session
    case hid
}

public struct DriveConfiguration: Sendable, Equatable {
    public var maxSteps: Int
    public var perActionTimeoutSeconds: TimeInterval
    public var maxActiveDurationSeconds: TimeInterval
    public var mouseNudgeThresholdPt: Double
    public var mouseNudgeWindowSeconds: TimeInterval
    public var enableCursorGlide: Bool
    public var enablePreviewMode: Bool
    public var previewDurationMs: Int
    public var allowCloud: Bool
    public var screenContext: ScreenContextMode
    public var privacyMode: PrivacyMode
    public var isUnattended: Bool
    public var maxUnattendedTier: RiskTier
    public var allowedBundleIDs: Set<String>
    public var allowedShortcuts: Set<String>
    public var enableBrowserLayer: Bool
    /// Strictly opt-in — Drive never requires Microphone permission.
    public var enableVoiceInterrupt: Bool
    public var preferredPostDestination: CGEventPostDestination
    public var pauseIdleTimeoutSeconds: TimeInterval
    public var sessionId: String
    public var targetDisplayId: CGDirectDisplayID?
    /// How long an app gets to react before Rot looks at the result.
    public var settleMs: Int
    /// Stop settling as soon as the front window stops changing; `settleMs` becomes the ceiling.
    public var adaptiveSettle: Bool
    /// Take the picture and read the controls at the same time.
    public var concurrentObservation: Bool
    /// Skip the picture between steps when the planner says it does not need one.
    public var lightweightObservation: Bool
    /// Cursor glide of 120-260 ms by distance instead of a fixed time.
    public var scaleGlideByDistance: Bool
    /// How long reading the window's controls may take before returning what it has.
    public var axBudgetMs: Int
    /// After the user's own mouse or keyboard paused a run, carry on once they have been quiet this long. Nil waits for Resume.
    public var autoResumeSeconds: Double?
    /// A blocked, declined or invalid step goes to the planner's history instead of ending the run.
    public var continuesAfterRefusal: Bool
    /// For an interface with no Resume button: an app the run's own step opened is carried on into, a switch by the
    /// user resumes once they go back, and `amend` ends a pause.
    public var followsOwnSteps: Bool

    public init(
        maxSteps: Int = 25,
        perActionTimeoutSeconds: TimeInterval = 5.0,
        maxActiveDurationSeconds: TimeInterval = 180.0,
        mouseNudgeThresholdPt: Double = 18.0,
        mouseNudgeWindowSeconds: TimeInterval = 0.25,
        enableCursorGlide: Bool = true,
        enablePreviewMode: Bool = true,
        previewDurationMs: Int = 280,
        allowCloud: Bool = false,
        screenContext: ScreenContextMode = .current,
        privacyMode: PrivacyMode = .perTurnConfirm,
        isUnattended: Bool = false,
        maxUnattendedTier: RiskTier = .t0Read,
        allowedBundleIDs: Set<String> = [],
        allowedShortcuts: Set<String> = [],
        enableBrowserLayer: Bool = true,
        enableVoiceInterrupt: Bool = false,
        preferredPostDestination: CGEventPostDestination = .session,
        pauseIdleTimeoutSeconds: TimeInterval = 300.0,
        sessionId: String = "drive",
        targetDisplayId: CGDirectDisplayID? = nil,
        settleMs: Int = 0,
        adaptiveSettle: Bool = false,
        concurrentObservation: Bool = false,
        lightweightObservation: Bool = false,
        scaleGlideByDistance: Bool = false,
        axBudgetMs: Int = 600,
        autoResumeSeconds: Double? = nil,
        continuesAfterRefusal: Bool = false,
        followsOwnSteps: Bool = false
    ) {
        self.followsOwnSteps = followsOwnSteps
        self.adaptiveSettle = adaptiveSettle
        self.concurrentObservation = concurrentObservation
        self.lightweightObservation = lightweightObservation
        self.scaleGlideByDistance = scaleGlideByDistance
        self.axBudgetMs = max(50, min(axBudgetMs, 2_000))
        self.autoResumeSeconds = autoResumeSeconds.map { max(0.1, $0) }
        self.continuesAfterRefusal = continuesAfterRefusal
        self.settleMs = max(0, min(settleMs, 3_000))
        self.maxSteps = max(1, min(maxSteps, 100))
        self.perActionTimeoutSeconds = max(0.5, perActionTimeoutSeconds)
        self.maxActiveDurationSeconds = max(5.0, maxActiveDurationSeconds)
        self.mouseNudgeThresholdPt = max(6.0, mouseNudgeThresholdPt)
        self.mouseNudgeWindowSeconds = max(0.05, mouseNudgeWindowSeconds)
        self.enableCursorGlide = enableCursorGlide
        self.enablePreviewMode = enablePreviewMode
        self.previewDurationMs = max(0, min(previewDurationMs, 2_000))
        self.allowCloud = allowCloud
        self.screenContext = screenContext
        self.privacyMode = privacyMode
        self.isUnattended = isUnattended
        self.maxUnattendedTier = maxUnattendedTier
        self.allowedBundleIDs = Set(allowedBundleIDs.map { $0.lowercased() })
        self.allowedShortcuts = allowedShortcuts
        self.enableBrowserLayer = enableBrowserLayer
        self.enableVoiceInterrupt = enableVoiceInterrupt
        self.preferredPostDestination = preferredPostDestination
        self.pauseIdleTimeoutSeconds = max(10.0, pauseIdleTimeoutSeconds)
        self.sessionId = sessionId
        self.targetDisplayId = targetDisplayId
    }
}

/// Retina & multi-display safe coordinate mapping aligned with C5 (`minX + clamp(u,0,1)*(w - 1/scale)`).
public enum DriveCoordinateMath {
    public static func cgPoint(
        for normalized: NormalizedPoint,
        in displayBoundsCG: CGRect,
        backingScaleFactor: Double
    ) -> CGPoint {
        let scale = max(1.0, backingScaleFactor.isFinite ? backingScaleFactor : 1.0)
        let inset = 1.0 / scale
        let usableW = max(0.0, displayBoundsCG.width - inset)
        let usableH = max(0.0, displayBoundsCG.height - inset)
        let u = normalized.x.isFinite ? min(1.0, max(0.0, normalized.x)) : 0.0
        let v = normalized.y.isFinite ? min(1.0, max(0.0, normalized.y)) : 0.0
        return CGPoint(
            x: displayBoundsCG.minX + u * usableW,
            y: displayBoundsCG.minY + v * usableH
        )
    }

    public static func normalizedPoint(
        from cgPoint: CGPoint,
        in displayBoundsCG: CGRect,
        backingScaleFactor: Double
    ) -> NormalizedPoint {
        let scale = max(1.0, backingScaleFactor.isFinite ? backingScaleFactor : 1.0)
        let inset = 1.0 / scale
        let usableW = max(1.0, displayBoundsCG.width - inset)
        let usableH = max(1.0, displayBoundsCG.height - inset)
        return NormalizedPoint.clamped(
            x: (cgPoint.x - displayBoundsCG.minX) / usableW,
            y: (cgPoint.y - displayBoundsCG.minY) / usableH
        )
    }

    public static func cgRect(
        for normalized: NormalizedRect,
        in displayBoundsCG: CGRect
    ) -> CGRect {
        CGRect(
            x: displayBoundsCG.minX + normalized.x * displayBoundsCG.width,
            y: displayBoundsCG.minY + normalized.y * displayBoundsCG.height,
            width: normalized.width * displayBoundsCG.width,
            height: normalized.height * displayBoundsCG.height
        )
    }

    public static func contains(point: NormalizedPoint, in rects: [NormalizedRect]) -> Bool {
        rects.contains { rect in
            point.x >= rect.x && point.x <= rect.maxX &&
            point.y >= rect.y && point.y <= rect.maxY
        }
    }

    /// Computes a deterministic 64-bit FNV-1a hash for arbitrary bytes/strings (loop detection).
    public static func fnv1a64(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }

    public static func fnv1a64(_ string: String) -> UInt64 {
        fnv1a64(string.utf8)
    }
}

/// Strict client-side action validator closing the v1 `contract.py` vs `Drive.swift` schema drift.
public enum DriveActionValidator {
    public static let maxTypeTextUTF16Length = 4_000

    public static let allowedNamedKeys: Set<String> = [
        "return", "enter", "tab", "escape", "esc", "backspace", "delete", "forward_delete",
        "space", "up", "down", "left", "right", "home", "end", "page_up", "page_down",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"
    ]

    public static let allowedModifiers: Set<String> = [
        "cmd", "command", "super", "ctrl", "control", "opt", "option", "alt", "shift"
    ]

    public static func validate(_ proposal: DriveActionProposal) -> Result<Void, AppError> {
        let action = proposal.action

        if let text = action.text {
            if text.utf16.count > maxTypeTextUTF16Length {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Typed text exceeds the maximum length (\(maxTypeTextUTF16Length) UTF-16 units)."
                ))
            }
            if containsForbiddenControlCharacters(text) {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Typed text contains forbidden control characters."
                ))
            }
        }

        switch action.kind {
        case .click, .doubleClick, .rightClick, .move:
            if action.point == nil && proposal.targetRef == nil && action.axLabel == nil {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Pointer action requires a normalized coordinate or target reference."
                ))
            }
            if let text = action.text, !text.isEmpty {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Pointer action must not carry text payload."
                ))
            }
        case .drag:
            guard action.point != nil, proposal.endPoint != nil else {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Drag action requires both start and end coordinates."
                ))
            }
        case .scroll:
            guard let delta = action.scrollDelta, delta.x.isFinite, delta.y.isFinite else {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Scroll action requires a finite scroll delta."
                ))
            }
        case .typeText, .axSetValue, .browserFill:
            guard let text = action.text, !text.isEmpty else {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Text entry action requires non-empty text."
                ))
            }
        case .hotkey:
            guard let keys = action.keys, !keys.isEmpty, keys.count <= 5 else {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Hotkey action requires between 1 and 5 keys."
                ))
            }
            for rawKey in keys {
                let key = rawKey.lowercased()
                let isSinglePrintable = key.count == 1 && key.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
                if !isSinglePrintable && !allowedNamedKeys.contains(key) && !allowedModifiers.contains(key) {
                    return .failure(AppError(
                        code: .invalidInput,
                        userMessage: "Unsupported key in hotkey: \(rawKey)"
                    ))
                }
            }
        case .axPress, .browserClick:
            if proposal.targetRef == nil && action.axLabel == nil && action.point == nil {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Semantic click requires a target reference, label, or coordinate."
                ))
            }
        case .openApp:
            guard let bundle = action.targetAppBundleId, !bundle.isEmpty else {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Open app action requires a target bundle identifier."
                ))
            }
        case .runShortcut:
            guard let name = proposal.shortcutName, !name.isEmpty, name.count <= 128 else {
                return .failure(AppError(
                    code: .invalidInput,
                    userMessage: "Shortcut action requires a valid shortcut name."
                ))
            }
        case .browserNavigate:
            guard let urlString = proposal.targetURL,
                  let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return .failure(AppError(
                    code: .securityViolation,
                    userMessage: "Browser navigation only permits http:// and https:// URLs."
                ))
            }
        case .wait, .screenshot, .done:
            break
        }

        return .success(())
    }

    public static func containsForbiddenControlCharacters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Allow \n (0x0A), \r (0x0D), \t (0x09); block all other C0, DEL (0x7F), NEL (0x85), LS/PS (0x2028/2029).
            if (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) ||
                v == 0x7F || v == 0x85 || v == 0x2028 || v == 0x2029 {
                return true
            }
        }
        return false
    }
}
