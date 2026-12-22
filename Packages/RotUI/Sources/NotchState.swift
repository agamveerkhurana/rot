import AppKit
import RotCore
import CoreGraphics
import Foundation

/// The 8 canonical states of the Rot Dynamic Notch / Floating Compact Bar.
public enum NotchMode: String, CaseIterable, Equatable, Sendable {
    case collapsed
    case listening
    case thinking
    case streaming
    case consent
    case drive
    case error
    case drawer

    /// Priority mapping into the single global `InputInterceptor` modal hierarchy (C3).
    /// Idle collapsed/passive states MUST remain `.none` so global Escape is never stolen.
    public func modalState(isTypingFocused: Bool, turnActive: Bool = true) -> InterceptorModalState {
        // A finished answer left on screen is passive, so Escape belongs to the app in front.
        if self == .streaming && !turnActive {
            return isTypingFocused ? .focusedRotWindow : .none
        }
        return switch self {
        case .drive: .drive
        case .listening: .voiceOrDictation
        case .thinking, .streaming: .thinkingOrSpeaking
        case .consent: .consent
        case .drawer: isTypingFocused ? .focusedRotWindow : .none
        case .error: isTypingFocused ? .focusedRotWindow : .none
        case .collapsed: isTypingFocused ? .focusedRotWindow : .none
        }
    }

    /// True when the panel should accept keyboard focus (`canBecomeKey`).
    public var allowsKeyFocus: Bool {
        switch self {
        case .collapsed, .drawer, .consent, .error, .streaming: true
        case .listening, .thinking, .drive: false
        }
    }

    /// Exact rule fixing v1's hair-trigger `didResignKey` dismissal bug:
    /// never destroy recording, thinking, consent, streaming responses, Drive, or an explicit drawer.
    public func shouldDismissOnResignKey(hasDraftText: Bool) -> Bool {
        switch self {
        case .collapsed: !hasDraftText
        case .listening, .thinking, .streaming, .consent, .drive, .error, .drawer: false
        }
    }
}

/// Hardware notch dimensions detected per `NSScreen` via `auxiliaryTopLeftArea`/`RightArea`.
public struct NotchMetrics: Equatable, Sendable {
    public let displayId: CGDirectDisplayID
    public let screenFrame: CGRect
    public let visibleFrame: CGRect
    public let notchRect: CGRect
    public let hasPhysicalNotch: Bool

    public init(
        displayId: CGDirectDisplayID,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        notchRect: CGRect,
        hasPhysicalNotch: Bool
    ) {
        self.displayId = displayId
        self.screenFrame = screenFrame
        self.visibleFrame = visibleFrame
        self.notchRect = notchRect
        self.hasPhysicalNotch = hasPhysicalNotch
    }

    @MainActor
    public static func detect(for screen: NSScreen) -> NotchMetrics {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let width = max(0, screen.frame.width - left.width - right.width)
            let height = screen.safeAreaInsets.top
            let rect = CGRect(x: left.maxX, y: screen.frame.maxY - height, width: width, height: height)
            return NotchMetrics(
                displayId: id,
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame,
                notchRect: rect,
                hasPhysicalNotch: width > 0
            )
        }
        return NotchMetrics(
            displayId: id,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            notchRect: .zero,
            hasPhysicalNotch: false
        )
    }
}

/// Pure layout calculator returning tightly fitted top-center-anchored AppKit window frames (C9).
/// Never allocates a full-screen transparent hit-test window.
public enum NotchGeometry {
    public static func useDynamicNotch(style: RotDisplayStyle, metrics: NotchMetrics) -> Bool {
        switch style {
        case .dynamicNotch: metrics.hasPhysicalNotch
        case .floatingBar: false
        case .auto: metrics.hasPhysicalNotch
        }
    }

    public static func contentSize(
        for mode: NotchMode,
        isExpandedForTyping: Bool,
        hasContextStrip: Bool,
        streamingHeight: CGFloat = 190,
        followUpCount: Int = 0,
        metrics: NotchMetrics,
        useNotch: Bool
    ) -> CGSize {
        let maxW = max(320, metrics.visibleFrame.width - 32)
        let maxH = max(48, metrics.visibleFrame.height - 24)
        let baseTop = useNotch ? max(metrics.notchRect.height, 32) : 0
        let size: CGSize
        switch mode {
        case .collapsed:
            if isExpandedForTyping {
                let extra: CGFloat = hasContextStrip ? 30 : 0
                size = CGSize(width: min(500, maxW), height: min(52 + extra + (useNotch ? 18 : 0), maxH))
            } else if useNotch {
                size = CGSize(width: min(max(metrics.notchRect.width + 72, 240), maxW), height: baseTop)
            } else {
                size = CGSize(width: min(440, maxW), height: 48)
            }
        case .listening:
            size = CGSize(width: min(500, maxW), height: min(58 + (useNotch ? 18 : 0), maxH))
        case .thinking:
            size = CGSize(width: min(440, maxW), height: min(48 + (useNotch ? 18 : 0), maxH))
        case .streaming:
            let chipHeight: CGFloat = followUpCount > 0 ? 40 : 0
            let clampedBody = min(max(streamingHeight, 120), 340)
            size = CGSize(width: min(540, maxW), height: min(clampedBody + chipHeight + (useNotch ? 22 : 0), maxH))
        case .consent:
            size = CGSize(width: min(500, maxW), height: min(302 + (useNotch ? 28 : 0), maxH))
        case .drive:
            size = CGSize(width: min(480, maxW), height: min(46 + (useNotch ? 18 : 0), maxH))
        case .error:
            size = CGSize(width: min(500, maxW), height: min(104 + (useNotch ? 18 : 0), maxH))
        case .drawer:
            size = CGSize(width: min(700, maxW), height: min(490, maxH))
        }
        return size
    }

    /// Computes AppKit global frame (bottom-left origin) pinned strictly to the top-center anchor.
    public static func frame(
        for mode: NotchMode,
        isExpandedForTyping: Bool,
        hasContextStrip: Bool,
        streamingHeight: CGFloat = 190,
        followUpCount: Int = 0,
        metrics: NotchMetrics,
        style: RotDisplayStyle
    ) -> CGRect {
        let useNotch = useDynamicNotch(style: style, metrics: metrics)
        let size = contentSize(
            for: mode,
            isExpandedForTyping: isExpandedForTyping,
            hasContextStrip: hasContextStrip,
            streamingHeight: streamingHeight,
            followUpCount: followUpCount,
            metrics: metrics,
            useNotch: useNotch
        )
        let topY = useNotch ? metrics.screenFrame.maxY : (metrics.visibleFrame.maxY - 10)
        let midX = useNotch ? metrics.notchRect.midX : metrics.visibleFrame.midX
        let rawX = midX - size.width / 2
        let clampedX = max(metrics.visibleFrame.minX + 8, min(metrics.visibleFrame.maxX - size.width - 8, rawX))
        let y = max(metrics.visibleFrame.minY + 8, topY - size.height)
        return CGRect(x: clampedX.rounded(), y: y.rounded(), width: size.width.rounded(), height: size.height.rounded())
    }
}

public struct ChatMessageItem: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable {
        case user
        case assistant
        case system
    }

    public let id: String
    public let turnId: TurnID?
    public let role: Role
    public var text: String
    public var citations: [Citation]
    public var replyDetails: String?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        turnId: TurnID? = nil,
        role: Role,
        text: String,
        citations: [Citation] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.turnId = turnId
        self.role = role
        self.text = text
        self.citations = citations
        self.createdAt = createdAt
    }
}

public struct AttachmentSelection: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let revision: String
    public init(id: String, name: String, revision: String) {
        self.id = id
        self.name = name
        self.revision = revision
    }
}

public struct WhatRotSeesSummary: Equatable, Sendable {
    public var activeAppName: String?
    public var windowTitle: String?
    public var browserURL: String?
    public var selectedTextPreview: String?
    public var attachedFiles: [String]
    public var redactedSensitiveApp: Bool

    public init(
        activeAppName: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        selectedTextPreview: String? = nil,
        attachedFiles: [String] = [],
        redactedSensitiveApp: Bool = false
    ) {
        self.activeAppName = activeAppName
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.selectedTextPreview = selectedTextPreview
        self.attachedFiles = attachedFiles
        self.redactedSensitiveApp = redactedSensitiveApp
    }

    public var isEmpty: Bool {
        activeAppName == nil && windowTitle == nil && browserURL == nil && selectedTextPreview == nil && attachedFiles.isEmpty && !redactedSensitiveApp
    }
}

public struct DriveHUDState: Equatable, Sendable {
    public var isActive: Bool
    public var isPaused: Bool
    public var appName: String
    public var stepIndex: Int
    public var totalSteps: Int
    public var currentActionLabel: String
    public var targetRect: NormalizedRect?
    public var displayId: CGDirectDisplayID?

    public init(
        isActive: Bool = false,
        isPaused: Bool = false,
        appName: String = "",
        stepIndex: Int = 0,
        totalSteps: Int = 0,
        currentActionLabel: String = "",
        targetRect: NormalizedRect? = nil,
        displayId: CGDirectDisplayID? = nil
    ) {
        self.isActive = isActive
        self.isPaused = isPaused
        self.appName = appName
        self.stepIndex = stepIndex
        self.totalSteps = totalSteps
        self.currentActionLabel = currentActionLabel
        self.targetRect = targetRect
        self.displayId = displayId
    }
}

/// Pure, `@MainActor` observable view model driving the 8-state Notch/Bar and Drawer.
@MainActor
public final class NotchViewModel: ObservableObject {
    @Published public var mode: NotchMode = .collapsed
    @Published public var isVisible = false
    @Published public var isExpandedForTyping = false
    @Published public var isTypingFocused = false
    @Published public var isTurnActive = false
    @Published public var displayStyle: RotDisplayStyle = .auto
    @Published public var appearance: RotAppearance = .system
    @Published public var stealthMode = false

    @Published public var draftText = ""
    /// Kept separate from the prompt and history. Only the explicit Copy button can export it.
    @Published public var dictationReview: String?
    public var onCopyDictation: ((String) -> Bool)?

    public func copyDictation() {
        guard let text = dictationReview, onCopyDictation?(text) == true else { return }
        collapse()
    }
    @Published public var partialTranscript = ""
    @Published public var rmsLevel: Double = 0
    @Published public var thinkingPhase = "Thinking…"
    @Published public var streamingText = ""
    @Published public private(set) var replyDetails: String?
    @Published public var currentTurnId: TurnID?
    @Published public var citations: [Citation] = []
    @Published public var followUps: [FollowUpChip] = []
    @Published public var activeConsent: ConsentRequest?
    @Published public var activeError: AppError?
    @Published public var messages: [ChatMessageItem] = []
    @Published public var whatRotSees = WhatRotSeesSummary()

    @Published public var privacyMode: PrivacyMode = .localOnly
    @Published public var screenContext: ScreenContextMode = .current
    @Published public var selectedDrawerTab = "chat"
    @Published public var quickActionsOpen = false
    @Published public var focusTick = 0
    @Published public var showWhatRotSees = false
    @Published public var driveHUD = DriveHUDState()

    public var onFrameChangeRequested: (() -> Void)?
    public var onSubmitPrompt: ((String) -> Void)?
    public var onDismissReply: ((TurnID) -> Void)?
    public var onCancelActive: (() -> Void)?
    public var onConsentDecision: ((ConsentRequest, ConsentDecision) -> Void)?
    public var onStartVoice: (() -> Void)?
    public var onStopVoice: (() -> Void)?
    /// Throws the recording away. `onStopVoice` ends it and sends what was heard.
    public var onCancelVoice: (() -> Void)?
    public var onStartDictation: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onToggleStealth: ((Bool) -> Void)?
    @Published public var selectedFiles: [AttachmentSelection] = []
    public var onRemoveFile: ((String) -> Void)?
    public var onAttachFile: ((URL) -> Void)?
    public var onClearOverlay: (() -> Void)?
    public var onDrivePauseToggle: (() -> Void)?
    public var onDriveStop: (() -> Void)?

    public init() {}

    public func transition(to next: NotchMode, focusInput: Bool = false) {
        guard next != .drive || BuildFeatures.drive else { return }
        guard activeConsent == nil || next == .consent else { return }
        if next != .drawer { dictationReview = nil }
        if next == .drawer, isTurnActive { syncDrawerReply() }
        mode = next
        if next == .collapsed && !focusInput {
            isExpandedForTyping = false
        } else if next == .collapsed && focusInput {
            isExpandedForTyping = true
        }
        isVisible = true
        if focusInput {
            isTypingFocused = true
            focusTick += 1
        }
        onFrameChangeRequested?()
    }

    public func collapse() {
        if activeConsent != nil { resolveConsent(.deny); return }
        if (mode == .streaming || mode == .drawer), !isTurnActive, let id = currentTurnId {
            onDismissReply?(id)
        }
        dictationReview = nil
        isTypingFocused = false
        isExpandedForTyping = false
        quickActionsOpen = false
        showWhatRotSees = false
        mode = .collapsed
        onFrameChangeRequested?()
    }

    private func syncDrawerReply() {
        guard let turn = currentTurnId, !streamingText.isEmpty else { return }
        if let idx = messages.lastIndex(where: { $0.turnId == turn && $0.role == .assistant }) {
            messages[idx].text = streamingText
            messages[idx].citations = citations
        } else {
            messages.append(ChatMessageItem(turnId: turn, role: .assistant, text: streamingText, citations: citations))
        }
    }

    public func stopRequest() {
        guard activeConsent == nil, isTurnActive || mode == .thinking else { return }
        onCancelActive?()
        isTurnActive = false
        if mode != .drawer { collapse() }
    }

    public func toggleDrawer() {
        if mode == .drawer && isVisible {
            if isTurnActive {
                isTypingFocused = false
                quickActionsOpen = false
                showWhatRotSees = false
                transition(to: streamingText.isEmpty ? .thinking : .streaming)
            } else {
                collapse()
            }
        } else {
            transition(to: .drawer, focusInput: true)
        }
    }

    public func apply(_ envelope: EventEnvelope) {
        switch envelope.event {
        case .turnStart(let start):
            isTurnActive = true
            currentTurnId = start.turnId
            replyDetails = nil
            streamingText = ""
            citations = []
            followUps = []
            activeError = nil
            thinkingPhase = start.screenContext == .off ? "Thinking…" : "Analyzing screen…"
            if mode != .drawer && mode != .drive {
                transition(to: .thinking)
            }
        case .textDelta(let delta):
            if let turnId = currentTurnId, turnId != delta.turnId { return }
            currentTurnId = delta.turnId
            streamingText += delta.delta
            if mode == .thinking {
                transition(to: .streaming)
            } else if mode == .drawer {
                syncDrawerReply()
            }
        case .toolCall(let call):
            thinkingPhase = friendlyPhase(for: call.name)
            onFrameChangeRequested?()
        case .toolResult:
            break
        case .citations(let items):
            citations = items
            if let turnId = currentTurnId,
               let idx = messages.lastIndex(where: { $0.turnId == turnId && $0.role == .assistant }) {
                messages[idx].citations = items
            }
            onFrameChangeRequested?()
        case .followups(let chips):
            followUps = Array(chips.prefix(3))
            onFrameChangeRequested?()
        case .consentRequest(let req):
            guard req.kind != .driveAction || BuildFeatures.drive else { return }
            quickActionsOpen = false
            showWhatRotSees = false
            isTypingFocused = false
            activeConsent = req
            transition(to: .consent)
        case .turnError(let err):
            isTurnActive = false
            activeError = err
            streamingText = ""
            transition(to: .error)
        case .turnCancelled(let cancelled):
            // A superseded turn must not collapse the one that replaced it.
            guard cancelled.reason != "superseded", currentTurnId == nil || currentTurnId == cancelled.turnId else { return }
            isTurnActive = false
            if mode == .thinking || mode == .listening || mode == .consent {
                activeConsent = nil
                collapse()
            }
        case .turnEnd(let end):
            isTurnActive = false
            let finalText = end.finalText.isEmpty ? streamingText : end.finalText
            if !finalText.isEmpty {
                if let idx = messages.lastIndex(where: { $0.turnId == end.turnId && $0.role == .assistant }) {
                    messages[idx].text = finalText
                    messages[idx].citations = citations
                } else {
                    messages.append(ChatMessageItem(turnId: end.turnId, role: .assistant, text: finalText, citations: citations))
                }
            }
            if let idx = messages.lastIndex(where: { $0.turnId == end.turnId && $0.role == .assistant }) {
                messages[idx].replyDetails = replyDetails
            }
            streamingText = finalText
            if mode == .thinking && !finalText.isEmpty {
                transition(to: .streaming)
            } else {
                onFrameChangeRequested?()
            }
        case .usage(let usage):
            guard isTurnActive, currentTurnId == envelope.turnId else { return }
            var fields = [usage.modelId]
            if let setting = usage.reasoningSetting { fields.append(setting) }
            if let cost = usage.estimatedCostUSD, cost.isFinite && cost > 0 {
                let amount = cost < 0.00001 ? "under $0.00001" : String(format: "$%.5f", cost)
                fields.append("Main reply est. " + amount)
            }
            replyDetails = fields.joined(separator: " · ")
        case .drawMark:
            break
        }
    }

    public func submitDraft() {
        guard activeConsent == nil else { return }
        guard dictationReview == nil else { return }
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        draftText = ""
        messages.append(ChatMessageItem(role: .user, text: trimmed))
        thinkingPhase = screenContext == .off ? "Thinking…" : "Analyzing screen…"
        if mode != .drawer {
            transition(to: .thinking)
        }
        onSubmitPrompt?(trimmed)
    }

    public func resolveConsent(_ decision: ConsentDecision, id: String? = nil) {
        guard let req = activeConsent, id == nil || req.id == id else { return }
        let safeDecision = req.hasDisclosure && req.expiresAt > Date() && decision.isPermitted(for: req) ? decision : .deny
        activeConsent = nil
        if safeDecision == .deny {
            collapse()
        } else {
            transition(to: .thinking)
        }
        onConsentDecision?(req, safeDecision)
    }

    /// Unified Escape decision matching C3 priority. Returns `true` if Escape was consumed.
    @discardableResult
    public func handleEscape() -> Bool {
        if activeConsent != nil && mode != .drive { resolveConsent(.deny); return true }
        if quickActionsOpen {
            quickActionsOpen = false
            return true
        }
        if showWhatRotSees {
            showWhatRotSees = false
            return true
        }
        switch mode {
        case .drive:
            driveHUD.isActive = false
            onDriveStop?()
            collapse()
            return true
        case .listening:
            partialTranscript = ""
            rmsLevel = 0
            if let onCancelVoice { onCancelVoice() } else { onStopVoice?() }
            collapse()
            return true
        case .consent:
            resolveConsent(.deny)
            return true
        case .thinking:
            stopRequest()
            return true
        case .streaming:
            if isTurnActive { onCancelActive?() }
            isTurnActive = false
            onClearOverlay?()
            collapse()
            return true
        case .error:
            activeError = nil
            collapse()
            return true
        case .drawer:
            toggleDrawer()
            return true
        case .collapsed:
            if isExpandedForTyping {
                collapse()
                return true
            }
            return false
        }
    }

    public var shouldAllowResignKeyDismiss: Bool {
        mode.shouldDismissOnResignKey(hasDraftText: !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    public var privacyLabel: String {
        switch privacyMode {
        case .localOnly: "Local"
        case .perTurnConfirm: "Confirm"
        case .cloudFast: screenContext == .off ? "Cloud · Text" : "Cloud"
        }
    }

    private func friendlyPhase(for toolName: String) -> String {
        switch toolName {
        case "point_on_screen", "annotate_overlay": "Locating target…"
        case "web_research": "Searching the web…"
        case "drive_desktop": "Planning desktop step…"
        default: "Running \(toolName)…"
        }
    }
}
