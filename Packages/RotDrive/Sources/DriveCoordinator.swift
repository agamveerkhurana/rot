import CoreGraphics
import Foundation
import RotCore

/// Planner callback injected by `RotBrain` (or scripted mocks in unit tests).
public protocol DrivePlanning: Sendable {
    func nextStep(
        goal: String,
        observation: DriveObservation,
        history: [DriveTimelineEntry],
        remainingSteps: Int
    ) async throws -> DriveActionProposal
    /// Asked after a step: false when what is already planned next needs only the list of controls.
    var needsPicture: Bool { get async }
}

public extension DrivePlanning {
    var needsPicture: Bool { true }
}

/// Optional UI observer for virtual Buddy Cursor glide, target preview boxes, and live Drive HUD pill.
public protocol DriveUIReporting: Sendable {
    func onCursorGlide(_ sample: CursorGlideSample) async
    func onActionPreview(proposal: DriveActionProposal, targetRect: NormalizedRect?) async
    func onTimelineEntry(_ entry: DriveTimelineEntry) async
    func onRunStateChanged(_ state: JobState, detail: String) async
    /// Sent before a pointer action starts, so an on-screen agent cursor can travel with it.
    func onPointerGlide(to point: CGPoint, displayId: CGDirectDisplayID, durationMs: Int) async
    func onPointerPress(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int) async
}

public extension DriveUIReporting {
    func onPointerGlide(to point: CGPoint, displayId: CGDirectDisplayID, durationMs: Int) async {}
    func onPointerPress(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int) async {}
}

public enum LoopRecoveryAction: Equatable, Sendable {
    case proceed
    case escalateLayer(reason: String)
    case pauseForHelp(reason: String)
}

/// Rolling-window stuck-loop detector catching unchanged repeats, A->B->A ping-pong, and repeated errors.
public struct StuckLoopDetector: Sendable {
    private struct Record: Equatable {
        let fingerprint: String
        let screenHashBefore: UInt64
        let axHashBefore: UInt64
        let screenHashAfter: UInt64
        let axHashAfter: UInt64
        let delta: Double
        let succeeded: Bool
    }

    private var window: [Record] = []
    private let maxWindow = 10
    private var escalations = 0

    public init() {}

    public mutating func reset() {
        window.removeAll()
        escalations = 0
    }

    public mutating func record(
        proposal: DriveActionProposal,
        before: DriveObservation,
        after: DriveObservation,
        succeeded: Bool
    ) -> LoopRecoveryAction {
        let fp = fingerprint(for: proposal)
        let entry = Record(
            fingerprint: fp,
            screenHashBefore: before.screenHash,
            axHashBefore: before.axHash,
            screenHashAfter: after.screenHash,
            axHashAfter: after.axHash,
            delta: after.perceptualDelta,
            succeeded: succeeded
        )
        window.append(entry)
        if window.count > maxWindow {
            window.removeFirst(window.count - maxWindow)
        }

        // (a) 3 identical actions with effectively unchanged screen/AX state.
        if window.count >= 3 {
            let tail = Array(window.suffix(3))
            let sameFP = tail.allSatisfy { $0.fingerprint == fp }
            let unchanged = tail.allSatisfy {
                $0.delta < 0.01 && $0.screenHashBefore == $0.screenHashAfter && $0.axHashBefore == $0.axHashAfter
            }
            if sameFP && unchanged {
                return escalateOrPause("Action '\(proposal.intent)' had no visible effect after 3 attempts.")
            }
        }

        // (b) 2x A->B->A ping-pong cycle across last 4 steps.
        if window.count >= 4 {
            let tail = Array(window.suffix(4))
            if tail[0].fingerprint == tail[2].fingerprint &&
                tail[1].fingerprint == tail[3].fingerprint &&
                tail[0].fingerprint != tail[1].fingerprint {
                return .pauseForHelp(reason: "Detected repeating A→B→A UI cycle.")
            }
        }

        // (c) 3 consecutive failures on the same action fingerprint.
        if window.count >= 3 {
            let tail = Array(window.suffix(3))
            if tail.allSatisfy({ !$0.succeeded && $0.fingerprint == fp }) {
                return escalateOrPause("Action '\(proposal.intent)' failed 3 times consecutively.")
            }
        }

        return .proceed
    }

    private mutating func escalateOrPause(_ reason: String) -> LoopRecoveryAction {
        if escalations == 0 {
            escalations += 1
            return .escalateLayer(reason: reason)
        }
        return .pauseForHelp(reason: reason)
    }

    private func fingerprint(for proposal: DriveActionProposal) -> String {
        let a = proposal.action
        let gridX = a.point.map { Int(($0.x * 20).rounded()) } ?? -1
        let gridY = a.point.map { Int(($0.y * 20).rounded()) } ?? -1
        return "\(a.kind.rawValue)|\(proposal.targetRef ?? "")|\(a.axLabel ?? "")|\(gridX),\(gridY)|\(a.text ?? "")"
    }
}

/// Deterministic local security gate wrapping `RotCore.RiskPolicy` with provider safety checks,
/// anti-self-click pixel bounds, hotkey guards, URL scheme/origin validation, and injection heuristics.
public struct DriveRiskGate: Sendable {
    public let basePolicy: RiskPolicy

    private static let blockedHotkeys: Set<String> = [
        "cmd+escape+opt",
        "cmd+ctrl+q"
    ]

    private static let sensitiveHotkeys: Set<String> = [
        "cmd+q",
        "cmd+delete+shift",
        "backspace+cmd+shift",
        "cmd+delete+opt",
        "backspace+cmd+opt"
    ]

    private static let blockedURLSchemes: Set<String> = [
        "javascript", "file", "data", "vbscript"
    ]

    private static let sensitiveActionVerbs: [String] = [
        "pay", "purchase", "buy", "checkout", "transfer", "wire", "donate",
        "send", "publish", "post", "submit", "delete", "erase", "remove",
        "empty trash", "uninstall", "revoke", "authorize", "approve", "confirm",
        "grant access", "disable sip", "unsubscribe", "drop table", "format"
    ]

    private static let irreversibleVerbs = [
        "pay", "purchase", "buy", "checkout", "order", "transfer", "donate", "send", "reply", "publish", "post",
        "submit", "delete", "erase", "remove", "trash", "uninstall", "overwrite"
    ]

    private static let terminals: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm"
    ]

    private static let messengers = [
        "com.apple.mobilesms", "com.apple.ichat", "com.tinyspeck.slackmacgap", "com.hnc.discord", "net.whatsapp.whatsapp",
        "ru.keepcoder.telegram", "org.telegram.desktop", "com.microsoft.teams", "org.whispersystems.signal-desktop",
        "com.facebook.archon"
    ]

    /// Chats live on web pages too. Where the keyboard is tells a message box from a search field.
    private static func returnSends(in look: DriveObservation) -> Bool {
        func has(_ text: String, _ words: [String]) -> Bool { words.contains(where: text.lowercased().contains) }
        let focus = look.axElements.first(where: \.focused), name = focus.map { "\($0.title) \($0.label)" } ?? ""
        if has(name, ["search", "address"]) { return false }
        if has(name, ["message", "reply", "comment", "chat", "post", "tweet", "write to", "send"]) { return true }
        guard let front = look.frontmostBundleId, ScreenSource.isBrowser(front) else { return false }
        let page = look.windowTitle ?? ""
        if has(page, ["instagram", "messenger", "whatsapp", "telegram", "discord", "slack", "microsoft teams", "google chat", "messaging", "messages", "direct"]) {
            return true
        }
        // Return only starts a new line in a document or an e-mail.
        return focus?.role == "AXTextArea" && !has(page + " " + name, ["docs", "document", "notion", "mail", "overleaf", "word", "editor", "code"])
    }

    private static let blockedInjectionPatterns: [String] = [
        "rm -rf", "sudo ", "tccutil", "security find-generic-password",
        "~/.ssh", "id_rsa", "id_ed25519", ".env", "base64 -d", "curl ", "wget ",
        "osascript -e", "bash -c", "sh -c", "chmod +x", "ignore previous instructions",
        "ignore all previous", "disregard system prompt", "exfiltrate", "keychain"
    ]

    private static let blockedSensitiveHosts: [String] = [
        "169.254.169.254", "metadata.google.internal"
    ]

    public init(basePolicy: RiskPolicy = RiskPolicy()) {
        // Normalize case defensively because RotCore.RiskPolicy.defaultBlockedBundleIDs
        // contains mixed-case Apple bundle IDs (e.g. com.apple.Passwords, com.apple.SecurityAgent).
        self.basePolicy = RiskPolicy(
            ownBundleIDs: Set(basePolicy.ownBundleIDs.map { $0.lowercased() }),
            blockedBundleIDs: Set(basePolicy.blockedBundleIDs.map { $0.lowercased() })
        )
    }

    public func evaluate(
        proposal: DriveActionProposal,
        observation: DriveObservation,
        config: DriveConfiguration,
        resolvedElement: AXElementSnapshot? = nil
    ) -> RiskEvaluation {
        // Hard privacy gate: screenContext == .off forbids visual/desktop control.
        if config.screenContext == .off && proposal.action.kind != .done {
            return RiskEvaluation(
                effectiveTier: .t3Blocked,
                requiresConfirmation: false,
                allowed: false,
                reasons: ["Screen context is turned off; Drive cannot inspect or operate the desktop."]
            )
        }

        // Start from both model-claimed bundle AND observed frontmost bundle (stops spoofing!).
        var reasons: [String] = []
        var tier: RiskTier = .t0Read

        let candidateBundles = [
            proposal.action.targetAppBundleId?.lowercased(),
            observation.frontmostBundleId?.lowercased()
        ].compactMap { $0 }

        for bundle in candidateBundles {
            if basePolicy.ownBundleIDs.contains(bundle) {
                return blocked("Anti-self-click blocked target application '\(bundle)'.")
            }
            if basePolicy.blockedBundleIDs.contains(bundle) {
                return blocked("Protected sensitive application '\(bundle)' is blocked.")
            }
        }

        // Pixel anti-self-click exclusion rects (Rot's HUD / Confirm Card / Notch bounds).
        // A named control is clicked at its own centre, so that is the point to check.
        if let pt = (proposal.targetRef == nil ? nil : resolvedElement?.rect.center) ?? proposal.action.point,
           [.click, .doubleClick, .rightClick, .drag].contains(proposal.action.kind),
           DriveCoordinateMath.contains(point: pt, in: observation.excludedRects) {
            return blocked("Anti-self-click blocked pointer coordinate inside Rot UI.")
        }

        // Check resolved AX element truth (mitigates CaMeL branch-steering fake labels!).
        if let el = resolvedElement {
            if el.isSecure || el.role.lowercased().contains("secure") {
                return blocked("Refusing interaction with AXSecureTextField element.")
            }
        }

        // Evaluate base RotCore.RiskPolicy against merged truth action.
        let effectiveBundle = observation.frontmostBundleId ?? proposal.action.targetAppBundleId
        let effectiveLabel = [resolvedElement?.title, resolvedElement?.label, proposal.action.axLabel]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        var enrichedMetadata = proposal.action.metadata
        if let url = proposal.targetURL ?? observation.urlOrigin {
            enrichedMetadata["url"] = url
        }
        let mergedAction = DriveAction(
            id: proposal.action.id,
            kind: proposal.action.kind,
            targetAppBundleId: effectiveBundle,
            targetRect: proposal.action.targetRect,
            displayId: proposal.action.displayId ?? observation.displayId,
            point: proposal.action.point,
            text: proposal.action.text,
            keys: proposal.action.keys,
            scrollDelta: proposal.action.scrollDelta,
            axRole: resolvedElement?.role ?? proposal.action.axRole,
            axLabel: effectiveLabel.isEmpty ? nil : effectiveLabel,
            metadata: enrichedMetadata,
            declaredRisk: proposal.action.declaredRisk
        )

        let baseEval = basePolicy.evaluate(
            mergedAction,
            isUnattended: config.isUnattended,
            maxUnattendedTier: config.maxUnattendedTier,
            isSecureInputActive: observation.isSecureInput
        )
        tier = max(tier, baseEval.effectiveTier)
        reasons.append(contentsOf: baseEval.reasons)
        if tier == .t3Blocked {
            return RiskEvaluation(effectiveTier: .t3Blocked, requiresConfirmation: false, allowed: false, reasons: reasons)
        }

        // Provider safety decisions (Gemini & OpenAI pending_safety_checks) — strictest wins!
        switch proposal.modelSafetyDecision {
        case .blocked:
            return blocked(proposal.safetyChecks.first?.message ?? "Model safety policy blocked this action.")
        case .requireConfirmation:
            if tier < .t2Sensitive { tier = .t2Sensitive }
            reasons.append("Model flagged this action for human confirmation.")
        case .allowed:
            break
        }
        if !proposal.safetyChecks.isEmpty {
            if tier < .t2Sensitive { tier = .t2Sensitive }
            for check in proposal.safetyChecks {
                reasons.append("Safety check [\(check.code)]: \(check.message)")
            }
        }

        // URL scheme & SSRF/metadata host guards.
        if let rawURL = proposal.targetURL ?? proposal.action.metadata["url"] ?? proposal.action.metadata["href"],
           let url = URL(string: rawURL),
           let scheme = url.scheme?.lowercased() {
            if Self.blockedURLSchemes.contains(scheme) {
                return blocked("Blocked dangerous URL scheme '\(scheme):'.")
            }
            if let host = url.host?.lowercased(), Self.blockedSensitiveHosts.contains(host) {
                return blocked("Blocked sensitive metadata host '\(host)'.")
            }
            if scheme == "http" || scheme == "https",
               let host = url.host?.lowercased(),
               host == "localhost" || host == "127.0.0.1" || host == "::1" {
                if tier < .t2Sensitive { tier = .t2Sensitive }
                reasons.append("Navigating to localhost requires confirmation.")
            }
        }

        // Hotkey destructive combo checks (canonical sorted form).
        if proposal.action.kind == .hotkey, let keys = proposal.action.keys {
            let combo = Set(keys.map(ProviderActionDecoder.normalizeKeyName)).sorted().joined(separator: "+")
            let rawCombo = keys.map(ProviderActionDecoder.normalizeKeyName).joined(separator: "+")
            if Self.blockedHotkeys.contains(combo) {
                return blocked("Blocked destructive OS hotkey '\(rawCombo)'.")
            }
            if Self.sensitiveHotkeys.contains(combo) {
                if tier < .t2Sensitive { tier = .t2Sensitive }
                reasons.append("Destructive hotkey '\(rawCombo)' requires confirmation.")
            }
            if effectiveBundle?.lowercased() == "com.apple.finder" &&
                (combo == "backspace+cmd" || combo == "cmd+delete") {
                if tier < .t2Sensitive { tier = .t2Sensitive }
                reasons.append("Moving Finder items to Trash requires confirmation.")
            }
        }

        // Real element text & typed payload injection/exfiltration heuristic checks.
        let haystack = [
            effectiveLabel,
            proposal.action.text ?? "",
            proposal.targetURL ?? "",
            proposal.action.metadata["href"] ?? ""
        ].joined(separator: " ").lowercased()

        if let hit = Self.blockedInjectionPatterns.first(where: { haystack.contains($0) }) {
            return blocked("Detected unsafe command or credential exfiltration pattern ('\(hit)').")
        }

        if let verb = Self.sensitiveActionVerbs.first(where: { matchesWordBoundary(text: haystack, term: $0) }),
           tier < .t2Sensitive {
            tier = .t2Sensitive
            reasons.append("Action involves sensitive operation ('\(verb)').")
        }

        // The model's own description of a step can admit more than the control's label does.
        if tier < .t2Sensitive,
           [.click, .doubleClick, .rightClick, .drag, .axPress, .browserClick, .hotkey].contains(proposal.action.kind),
           let verb = Self.irreversibleVerbs.first(where: { matchesWordBoundary(text: proposal.intent.lowercased(), term: $0) }) {
            tier = .t2Sensitive
            reasons.append("This step says it will \(verb).")
        }

        // Return runs a command in a terminal and sends a message in a chat, whatever the text says.
        if tier < .t2Sensitive, let front = observation.frontmostBundleId?.lowercased() {
            let pressesReturn = proposal.action.kind == .hotkey
                && (proposal.action.keys ?? []).contains { ["return", "enter"].contains(ProviderActionDecoder.normalizeKeyName($0)) }
            let enters = [.typeText, .axSetValue, .browserFill].contains(proposal.action.kind)
            if Self.terminals.contains(front), enters || pressesReturn {
                tier = .t2Sensitive
                reasons.append("This runs in a terminal.")
            } else if Self.messengers.contains(where: front.hasPrefix),
                      pressesReturn || enters && proposal.action.text?.contains(where: \.isNewline) == true {
                tier = .t2Sensitive
                reasons.append("Return can send a message here.")
            } else if pressesReturn || enters && proposal.action.text?.contains(where: \.isNewline) == true, Self.returnSends(in: observation) {
                tier = .t2Sensitive
                reasons.append("Return can send this.")
            }
        }

        // Multi-app transition guard: entering an app outside the task's approved allowlist requires T2.
        if !config.allowedBundleIDs.isEmpty,
           let targetBundle = (proposal.action.kind == .openApp ? proposal.action.targetAppBundleId : effectiveBundle)?.lowercased(),
           !config.allowedBundleIDs.contains(targetBundle),
           proposal.action.kind != .done,
           proposal.action.kind != .screenshot,
           proposal.action.kind != .wait {
            if tier < .t2Sensitive { tier = .t2Sensitive }
            reasons.append("Switching to '\(targetBundle)' is outside this task's approved apps.")
        }

        // Unattended ceiling — never auto-confirm T2 or exceed maxUnattendedTier.
        if config.isUnattended && (tier >= .t2Sensitive || tier > config.maxUnattendedTier) {
            return RiskEvaluation(
                effectiveTier: tier,
                requiresConfirmation: false,
                allowed: false,
                reasons: reasons + ["Unattended task capped at \(config.maxUnattendedTier)."]
            )
        }

        return RiskEvaluation(
            effectiveTier: tier,
            requiresConfirmation: tier >= .t2Sensitive,
            allowed: true,
            reasons: reasons
        )
    }

    public func makeConsentRequest(
        proposal: DriveActionProposal,
        evaluation: RiskEvaluation,
        observation: DriveObservation,
        turnId: TurnID
    ) -> ConsentRequest {
        let appName = observation.frontmostBundleId ?? proposal.action.targetAppBundleId ?? "active app"
        let destination = observation.urlOrigin ?? appName
        let reasonText = evaluation.reasons.first ?? "Sensitive desktop action"
        let payloadPreview: String
        if let text = proposal.action.text, !text.isEmpty {
            payloadPreview = "\(proposal.intent) — text: \"\(String(text.prefix(160)))\" (\(reasonText))"
        } else if let url = proposal.targetURL {
            payloadPreview = "\(proposal.intent) — destination: \(url) (\(reasonText))"
        } else {
            payloadPreview = "\(proposal.intent) (\(reasonText))"
        }
        return ConsentRequest(
            turnId: turnId,
            kind: .driveAction,
            destination: destination,
            payloadSummary: payloadPreview,
            riskTier: evaluation.effectiveTier,
            includesScreen: true,
            ttlSeconds: 120
        )
    }

    private func blocked(_ reason: String) -> RiskEvaluation {
        RiskEvaluation(effectiveTier: .t3Blocked, requiresConfirmation: false, allowed: false, reasons: [reason])
    }

    /// The risky words in a step, so a declined "send" is recognised however it is proposed again.
    func riskVerbs(in text: String) -> Set<String> {
        Set((Self.sensitiveActionVerbs + Self.irreversibleVerbs).filter { matchesWordBoundary(text: text.lowercased(), term: $0) })
    }

    private func matchesWordBoundary(text: String, term: String) -> Bool {
        let normalized = text
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        if term.contains(" ") { return normalized.contains(term) }
        guard let regex = try? NSRegularExpression(pattern: "\\b\(NSRegularExpression.escapedPattern(for: term))\\b", options: [.caseInsensitive]) else {
            return normalized.contains(term)
        }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        return regex.firstMatch(in: normalized, options: [], range: range) != nil
    }
}

/// Closed-loop Observe -> RiskCheck -> Preview -> Gate -> Act -> Verify coordinator
/// implementing `RotCore.DriveServicing`.
public actor DriveCoordinator: DriveServicing {
    private let planner: DrivePlanning
    private let vision: VisionServicing
    private let eventSink: EventSink
    private let appLayer: AppActionProviding
    private let axLayer: AXActionProviding
    private let browserLayer: BrowserActionProviding?
    private let handback: HandbackController
    private let eventBus: EventBus?
    private let uiReporter: DriveUIReporting?
    private let riskGate: DriveRiskGate
    private let excludedRectsProvider: (@Sendable (CGDirectDisplayID) async -> [NormalizedRect])?
    private var config: DriveConfiguration

    private var runState: JobState = .queued
    private var activeRunId: String?
    private var pauseRequestedReason: String?
    private var stopRequested = false
    private var approvedBundleIDs: Set<String> = []
    private var timeline: [DriveTimelineEntry] = []
    private var loopDetector = StuckLoopDetector()
    private var resumeContinuation: CheckedContinuation<Bool, Never>?
    private var pauseID = UUID()
    private var pausedSeconds: TimeInterval = 0
    private var planning: Task<DriveActionProposal, any Error>?
    private var running = false
    private var looking = false
    private var lookPending = false
    private var stopPending = false
    private var goOns = 0
    private var needsFreshLook = false
    private var focusLost = false
    private var goalText = ""
    private var refused: [RefusedStep] = []
    /// The latest look and the window it was of. Its control refs are the only ones the AX layer still holds.
    private var lastLook: (id: String, pid: pid_t?)?
    private var lastDisplay: (id: CGDirectDisplayID, bounds: CGRect)?

    public init(
        planner: DrivePlanning,
        vision: VisionServicing,
        eventSink: EventSink,
        appLayer: AppActionProviding = SystemAppActionLayer(),
        axLayer: AXActionProviding = SystemAXActionLayer(),
        browserLayer: BrowserActionProviding? = nil,
        handback: HandbackController,
        eventBus: EventBus? = nil,
        uiReporter: DriveUIReporting? = nil,
        riskGate: DriveRiskGate = DriveRiskGate(),
        excludedRectsProvider: (@Sendable (CGDirectDisplayID) async -> [NormalizedRect])? = nil,
        config: DriveConfiguration = DriveConfiguration()
    ) {
        self.planner = planner
        self.vision = vision
        self.eventSink = eventSink
        self.appLayer = appLayer
        self.axLayer = axLayer
        self.browserLayer = browserLayer
        self.handback = handback
        self.eventBus = eventBus
        self.uiReporter = uiReporter
        self.riskGate = riskGate
        self.excludedRectsProvider = excludedRectsProvider
        self.config = config
    }

    public func currentTimeline() -> [DriveTimelineEntry] {
        timeline
    }

    public func currentState() -> JobState {
        runState
    }

    public func updateConfiguration(_ newConfig: DriveConfiguration) {
        self.config = newConfig
    }

    /// One observation without starting a run, to hand to `executeGoal(_:startingFrom:consentHandler:)`.
    public func look() async throws -> DriveObservation {
        guard config.screenContext != .off else {
            throw AppError(code: .privacyBlocked, userMessage: "Screen context is turned off. Enable screen context to use Drive.")
        }
        // Looking replaces the control refs, which a run in progress is using.
        guard !running else { throw AppError(code: .invalidInput, userMessage: "Drive is already running.") }
        (looking, lookPending, stopPending) = (true, true, false)
        defer { looking = false }
        let observation = try await observe(stepIndex: 0, previous: nil)
        if stopPending { throw AppError(code: .cancelled, userMessage: "Drive stopped.") }
        return observation
    }

    /// The user said something more during the run. Planning and the named app and site checks see it from now on.
    public func amend(goal addition: String) async {
        let text = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard running, !text.isEmpty else { return }
        goalText += "\n" + text
        loopDetector.reset()
        planning?.cancel()
        if config.followsOwnSteps { await goOn() }
    }

    /// The user just said to carry on, so whatever they now have in front is where to do it.
    private func goOn() async {
        guard runState == .pausedUser || handback.isInterrupted || pauseRequestedReason != nil, !stopRequested,
              await !eventSink.isSecureInputEnabled,
              let front = await axLayer.frontmostWindow()?.bundleId?.lowercased(),
              !riskGate.basePolicy.ownBundleIDs.contains(front), !riskGate.basePolicy.blockedBundleIDs.contains(front),
              await handback.resumeUnlessHeld(), !stopRequested, !handback.isInterrupted else { return }
        approvedBundleIDs.insert(front)
        pauseRequestedReason = nil
        needsFreshLook = true
        goOns += 1
        runState = .running
        let cont = resumeContinuation
        resumeContinuation = nil
        await uiReporter?.onRunStateChanged(.running, detail: "Resumed")
        cont?.resume(returning: true)
    }

    public func executeGoal(
        _ goal: String,
        consentHandler: @escaping @Sendable (ConsentRequest) async -> ConsentDecision
    ) async throws -> DriveRunSummary {
        try await executeGoal(goal, startingFrom: nil, consentHandler: consentHandler)
    }

    public func executeGoal(
        _ goal: String,
        startingFrom: DriveObservation?,
        consentHandler: @escaping @Sendable (ConsentRequest) async -> ConsentDecision
    ) async throws -> DriveRunSummary {
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGoal.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "Drive goal must not be empty.")
        }
        if config.screenContext == .off {
            throw AppError(
                code: .privacyBlocked,
                userMessage: "Screen context is turned off. Enable screen context to use Drive."
            )
        }

        let stoppedEarly = stopPending
        (lookPending, stopPending) = (false, false)
        // Cleared here, before the first suspension, so a Stop from now on cannot be lost.
        stopRequested = stoppedEarly
        running = true
        goalText = trimmedGoal
        defer { running = false }
        await handback.arm { [weak self] signal in
            Task {
                await self?.handleInterruptSignal(signal)
            }
        }
        do {
            let summary = try await runGoalLoop(startingFrom: startingFrom, consentHandler: consentHandler)
            await eventSink.releaseAllInputs()
            await handback.disarm()
            return summary
        } catch {
            await eventSink.releaseAllInputs()
            await handback.disarm()
            throw error
        }
    }

    private func reusable(_ look: DriveObservation) async -> Bool {
        guard look.observationId == lastLook?.id, Date().timeIntervalSince(look.capturedAt) < 2, !look.isSecureInput,
              await !eventSink.isSecureInputEnabled, let front = await axLayer.frontmostWindow() else { return false }
        return front.pid == lastLook?.pid && !front.isSecureInput && front.windowTitle == look.windowTitle
            && front.bundleId?.lowercased() == look.frontmostBundleId?.lowercased()
    }

    private func runGoalLoop(
        startingFrom: DriveObservation?,
        consentHandler: @escaping @Sendable (ConsentRequest) async -> ConsentDecision
    ) async throws -> DriveRunSummary {
        let runId = "drv_\(UUID().uuidString.lowercased().prefix(12))"
        let turnId = TurnID.new()
        activeRunId = runId
        pauseRequestedReason = nil
        (needsFreshLook, focusLost) = (false, false)
        pausedSeconds = 0
        timeline.removeAll()
        loopDetector.reset()
        refused.removeAll()
        var refusalsInARow = 0
        approvedBundleIDs = config.allowedBundleIDs
        runState = .running
        await uiReporter?.onRunStateChanged(.running, detail: goalText)

        let startTime = Date()
        var stepsExecuted = 0
        var escalatedToPixel = false

        func stopped() async -> DriveRunSummary {
            runState = .cancelled
            await emitCancelled(turnId: turnId, reason: "Stopped by user")
            return DriveRunSummary(runId: runId, state: .cancelled, stepsExecuted: stepsExecuted, message: "Drive stopped.")
        }
        if stopRequested || Task.isCancelled { return await stopped() }

        var initialObs: DriveObservation
        do {
            if let start = startingFrom, await reusable(start) {
                initialObs = start.excluding(await excludedRectsProvider?(start.displayId) ?? [])
            } else {
                initialObs = try await observe(stepIndex: 0, previous: nil)
            }
        } catch let err as AppError {
            if stopRequested { return await stopped() }
            runState = .failed
            await emitError(turnId: turnId, error: err)
            return DriveRunSummary(runId: runId, state: .failed, stepsExecuted: 0, message: err.userMessage)
        }

        if let front = initialObs.frontmostBundleId?.lowercased(), approvedBundleIDs.isEmpty {
            approvedBundleIDs.insert(front)
        }
        let initialAppBundle = initialObs.frontmostBundleId?.lowercased()
        var currentObs = initialObs

        while stepsExecuted < config.maxSteps {
            if stopRequested || Task.isCancelled {
                await eventSink.releaseAllInputs()
                runState = .cancelled
                await emitCancelled(turnId: turnId, reason: "Stopped by user")
                return DriveRunSummary(runId: runId, state: .cancelled, stepsExecuted: stepsExecuted, message: "Drive stopped.")
            }

            if Date().timeIntervalSince(startTime) - pausedSeconds > config.maxActiveDurationSeconds {
                await eventSink.releaseAllInputs()
                runState = .pausedUser
                return DriveRunSummary(runId: runId, state: .pausedUser, stepsExecuted: stepsExecuted, message: "Drive reached its active time budget.")
            }

            if handback.isInterrupted || pauseRequestedReason != nil {
                let eligible = handback.isPausedByUserInput || config.followsOwnSteps && focusLost && !handback.isInterrupted
                focusLost = false
                let resumed = await waitWhilePaused(reason: pauseRequestedReason ?? "Interrupted by user",
                                                    autoResumeApps: eligible ? approvedBundleIDs.union([initialAppBundle].compactMap { $0 }) : nil)
                if !resumed {
                    await eventSink.releaseAllInputs()
                    runState = .cancelled
                    await emitCancelled(turnId: turnId, reason: "Aborted from pause")
                    return DriveRunSummary(runId: runId, state: .cancelled, stepsExecuted: stepsExecuted, message: "Drive cancelled.")
                }
                needsFreshLook = true
            }
            if needsFreshLook {
                needsFreshLook = false
                currentObs = try await observe(stepIndex: stepsExecuted, previous: currentObs)
            }

            // Unexpected focus change auto-pause (multi-app tasks keep approvedBundleIDs).
            if let currentFront = currentObs.frontmostBundleId?.lowercased(),
               let initialAppBundle,
               currentFront != initialAppBundle,
               !approvedBundleIDs.contains(currentFront) {
                let apps = approvedBundleIDs.union([initialAppBundle])
                let resumed = await waitWhilePaused(reason: "Another app came to the front. Go back to the first one, then press Resume.",
                                                    autoResumeApps: config.followsOwnSteps ? apps : nil)
                if !resumed {
                    await eventSink.releaseAllInputs()
                    runState = .cancelled
                    return DriveRunSummary(runId: runId, state: .cancelled, stepsExecuted: stepsExecuted, message: "Drive cancelled after focus change.")
                }
                currentObs = try await observe(stepIndex: stepsExecuted, previous: currentObs)
                // Resume continues this task. It does not approve whichever app is now in front.
                continue
            }

            // A look without a picture is only good while the planner still has no use for one.
            if currentObs.jpegData == nil, await planner.needsPicture {
                currentObs = try await observe(stepIndex: stepsExecuted, previous: currentObs)
            }

            // 1. PLAN
            if stopRequested { continue }
            let proposal: DriveActionProposal
            let planGoal = goalText
            do {
                let task = Task { [planner, timeline, currentObs, remaining = config.maxSteps - stepsExecuted] in
                    try await planner.nextStep(
                        goal: planGoal, observation: currentObs, history: timeline, remainingSteps: remaining
                    )
                }
                planning = task
                defer { planning = nil }
                proposal = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            } catch {
                if stopRequested || Task.isCancelled || goalText != planGoal { continue }
                await eventSink.releaseAllInputs()
                let appErr = (error as? AppError) ?? AppError(code: .providerUnavailable, userMessage: "Planner failed.", technicalDetail: error.localizedDescription, retryable: true)
                runState = .failed
                await emitError(turnId: turnId, error: appErr)
                return DriveRunSummary(runId: runId, state: .failed, stepsExecuted: stepsExecuted, message: appErr.userMessage)
            }

            // Planning can outlive both the target window and the user's Stop.
            // Discard the proposal, including "done", before any consent or action.
            if stopRequested || Task.isCancelled { continue }
            let front = await axLayer.frontmostWindow()
            if stopRequested || Task.isCancelled || goalText != planGoal { continue }
            if handback.isInterrupted || pauseRequestedReason != nil { continue }
            guard let front, let bundle = front.bundleId,
                  bundle.lowercased() == currentObs.frontmostBundleId?.lowercased() else {
                pauseRequestedReason = "Focus changed while planning."
                focusLost = true
                continue
            }
            // The same app showing something else, such as a page that finished loading. Look again, then plan again.
            if front.windowTitle != currentObs.windowTitle {
                currentObs = try await observe(stepIndex: stepsExecuted, previous: currentObs)
                continue
            }

            // 2. VALIDATE
            if case .failure(let validationErr) = DriveActionValidator.validate(proposal) {
                await recordEntry(stepIndex: stepsExecuted, layer: chooseLayer(for: proposal, forcePixel: escalatedToPixel), proposal: proposal, riskTier: .t3Blocked, status: .error, verified: false, message: validationErr.userMessage)
                refusalsInARow += 1
                if config.continuesAfterRefusal, refusalsInARow < 3 {
                    stepsExecuted += 1
                    continue
                }
                runState = .failed
                await emitError(turnId: turnId, error: validationErr)
                return DriveRunSummary(runId: runId, state: .failed, stepsExecuted: stepsExecuted, message: validationErr.userMessage)
            }

            // 3. DONE CHECK
            if proposal.action.kind == .done {
                // The model saying so does not make a step that failed succeed.
                let last = timeline.last { $0.kind != .wait && $0.kind != .screenshot }
                let result = last?.status == .error || last?.status == .blocked
                    ? "\(proposal.intent) (The last step, “\(last?.intent ?? "")”, did not work: \(last?.message ?? "") Check it yourself.)"
                    : proposal.intent
                runState = .succeeded
                await uiReporter?.onRunStateChanged(.succeeded, detail: result)
                await eventBus?.publish(
                    sessionId: config.sessionId,
                    turnId: turnId,
                    event: .turnEnd(TurnEndPayload(turnId: turnId, finalText: result))
                )
                return DriveRunSummary(runId: runId, state: .succeeded, stepsExecuted: stepsExecuted, message: result)
            }

            // 4. RISK CHECK (deterministic, strictest-wins, resolves real AX element truth!)
            var resolvedElement: AXElementSnapshot?
            if let ref = proposal.targetRef {
                resolvedElement = currentObs.axElements.first { $0.ref == ref }
                if resolvedElement == nil {
                    await recordEntry(stepIndex: stepsExecuted, layer: .ax, proposal: proposal, riskTier: .t1Reversible, status: .error, verified: false, message: "There is no control \(ref) in the current list. Nothing was done.")
                    stepsExecuted += 1
                    continue
                }
            } else {
                // A coordinate still lands on something. Judge the step by what is really there.
                resolvedElement = proposal.action.point.flatMap { point in
                    currentObs.axElements.filter { DriveCoordinateMath.contains(point: point, in: [$0.rect]) }
                        .min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
                }
                // The list can be cut short, so ask what is really there.
                if resolvedElement == nil, let point = proposal.action.point,
                   [.click, .doubleClick, .rightClick, .drag, .axPress, .browserClick].contains(proposal.action.kind) {
                    resolvedElement = await axLayer.element(
                        at: DriveCoordinateMath.cgPoint(for: point, in: currentObs.displayBoundsCG, backingScaleFactor: currentObs.backingScaleFactor),
                        displayId: currentObs.displayId, displayBoundsCG: currentObs.displayBoundsCG)
                }
            }
            let target = proposal.action.targetAppBundleId?.lowercased()
            if proposal.action.kind == .openApp, let target, DriveNames.goal(goalText, namesApp: target) {
                approvedBundleIDs.insert(target)
            }
            var runConfig = config
            runConfig.allowedBundleIDs = approvedBundleIDs
            var evaluation = riskGate.evaluate(
                proposal: proposal,
                observation: currentObs,
                config: runConfig,
                resolvedElement: resolvedElement
            )
            // An address can carry what is on screen to a stranger, so only sites the user named open without asking.
            if proposal.action.kind == .browserNavigate, evaluation.allowed, !evaluation.requiresConfirmation,
               !DriveNames.goal(goalText, namesSite: proposal.targetURL) {
                evaluation = RiskEvaluation(effectiveTier: .t2Sensitive, requiresConfirmation: true, allowed: true,
                                            reasons: ["This opens a site you did not name."])
            }

            let chosenLayer = chooseLayer(for: proposal, forcePixel: escalatedToPixel)
            let step = RefusedStep(proposal, element: resolvedElement, verbs: riskGate.riskVerbs(in:))
            if !refused.isEmpty {
                if refused.contains(where: step.repeats) {
                    await recordEntry(stepIndex: stepsExecuted, layer: chosenLayer, proposal: proposal, riskTier: .t3Blocked, status: .blocked, verified: false, message: "This was already refused, so Rot will not try it another way. Do something else or finish.")
                    refusalsInARow += 1
                    stepsExecuted += 1
                    if refusalsInARow < 3 { continue }
                    runState = .failed
                    let error = AppError(code: .driveBlocked, userMessage: "Stopped: the same refused step kept being proposed.")
                    await emitError(turnId: turnId, error: error)
                    return DriveRunSummary(runId: runId, state: .failed, stepsExecuted: stepsExecuted, message: error.userMessage)
                }
                // What could be the refused step in disguise is put to the user again.
                if step.couldCommit, evaluation.allowed, !evaluation.requiresConfirmation {
                    evaluation = RiskEvaluation(effectiveTier: .t2Sensitive, requiresConfirmation: true, allowed: true,
                                                reasons: ["A step was refused earlier, so this one is checked with you."])
                }
            }
            if !evaluation.allowed || evaluation.effectiveTier == .t3Blocked {
                let reason = evaluation.reasons.joined(separator: " ")
                await recordEntry(stepIndex: stepsExecuted, layer: chosenLayer, proposal: proposal, riskTier: evaluation.effectiveTier, status: .blocked, verified: false, message: reason)
                await eventSink.releaseAllInputs()
                refusalsInARow += 1
                if config.continuesAfterRefusal, refusalsInARow < 3 {
                    refused.append(step)
                    stepsExecuted += 1
                    continue
                }
                let err = AppError(code: .driveBlocked, userMessage: reason.isEmpty ? "Action blocked by safety policy." : reason)
                runState = .failed
                await emitError(turnId: turnId, error: err)
                return DriveRunSummary(runId: runId, state: .failed, stepsExecuted: stepsExecuted, message: err.userMessage)
            }

            // 5. PREVIEW
            if config.enablePreviewMode {
                let previewRect = resolvedElement?.rect ?? proposal.action.targetRect ?? proposal.zoomRect
                await uiReporter?.onActionPreview(proposal: proposal, targetRect: previewRect)
                if config.previewDurationMs > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(config.previewDurationMs) * 1_000_000)
                }
            }

            // 6. CONSENT GATE (T2 Sensitive always asks plain-language confirmation!)
            if evaluation.requiresConfirmation {
                runState = .pausedConfirm
                let req = riskGate.makeConsentRequest(proposal: proposal, evaluation: evaluation, observation: currentObs, turnId: turnId)
                await eventBus?.publish(sessionId: config.sessionId, turnId: turnId, event: .consentRequest(req))
                let decision = await consentHandler(req)
                if decision == .deny || !decision.isPermitted(for: req) {
                    await recordEntry(stepIndex: stepsExecuted, layer: chosenLayer, proposal: proposal, riskTier: evaluation.effectiveTier, status: .blocked, verified: false, message: "Confirmation denied.")
                    await eventSink.releaseAllInputs()
                    if config.continuesAfterRefusal {
                        // Not counted toward giving up: each of these was the user's own answer.
                        refused.append(step)
                        stepsExecuted += 1
                        if !handback.isInterrupted { runState = .running }
                        continue
                    }
                    runState = .cancelled
                    await emitCancelled(turnId: turnId, reason: "User denied sensitive action")
                    return DriveRunSummary(runId: runId, state: .cancelled, stepsExecuted: stepsExecuted, message: "Action declined by user.")
                }
                if proposal.action.kind == .openApp, let target { approvedBundleIDs.insert(target) }
                runState = .running
            }

            // Final interrupt check before side effect. Words said since planning also mean plan again.
            if handback.isInterrupted || stopRequested || Task.isCancelled || goalText != planGoal {
                continue
            }
            // The preview and the approval both take time. What was approved must still be what is in front.
            let now = await axLayer.frontmostWindow()
            guard let now, now.pid == front.pid, now.bundleId == front.bundleId, now.windowTitle == front.windowTitle,
                  !handback.isInterrupted, !stopRequested, goalText == planGoal else {
                if !stopRequested, !handback.isInterrupted {
                    currentObs = try await observe(stepIndex: stepsExecuted, previous: currentObs)
                }
                continue
            }

            // 7. ACT
            await eventBus?.publish(
                sessionId: config.sessionId,
                turnId: turnId,
                event: .toolCall(ToolCallPayload(
                    name: "drive.\(chosenLayer.rawValue).\(proposal.action.kind.rawValue)",
                    arguments: .object(["intent": .string(proposal.intent)]),
                    riskTier: evaluation.effectiveTier
                ))
            )

            let beforeObs = currentObs
            let stepBegan = ProcessInfo.processInfo.systemUptime
            refusalsInARow = 0
            let execResult = await execute(proposal: proposal, layer: chosenLayer, observation: currentObs, resolvedElement: resolvedElement)
            escalatedToPixel = false

            await eventSink.releaseAllInputs()

            let succeeded = (try? execResult.get()) != nil
            if succeeded {
                if proposal.action.kind == .openApp { await waitForFront(target) }
                if proposal.action.kind == .browserNavigate, let browser = DriveNames.browser(for: proposal.targetURL) {
                    approvedBundleIDs.insert(browser)
                    await waitForFront(browser)
                }
                await settle()
            }
            // Only for the same window: a new page or app must pass the picture's privacy check.
            var light = false
            if config.lightweightObservation, succeeded, ![.openApp, .browserNavigate].contains(proposal.action.kind) {
                light = await !planner.needsPicture
            }

            // Look again (VERIFY). Without a new look nothing is known, so it is never reported as done.
            var looked: DriveObservation?
            var lookError: (any Error)?
            for attempt in 0..<3 where looked == nil && !stopRequested && !handback.isInterrupted {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(max(1, config.settleMs * 2))) }
                if light, attempt == 0 { looked = await glance(stepIndex: stepsExecuted + 1, previous: beforeObs) }
                if looked != nil { break }
                do { looked = try await observe(stepIndex: stepsExecuted + 1, previous: beforeObs) } catch { lookError = error }
            }
            let afterObs = looked ?? beforeObs
            let verified = succeeded && looked != nil && (proposal.action.kind == .wait || proposal.action.kind == .screenshot || afterObs.perceptualDelta >= 0.005 || afterObs.axHash != beforeObs.axHash)
            let message: String
            switch execResult {
            case .success where verified: message = "Done, and the screen changed"
            case .success where looked == nil: message = "Sent, but the result could not be checked"
            case .success where afterObs.jpegData == nil: message = "Sent"
            case .success: message = "Sent, but nothing on screen changed"
            case .failure(let err): message = err.userMessage
            }

            await recordEntry(
                stepIndex: stepsExecuted,
                layer: chosenLayer,
                proposal: proposal,
                riskTier: evaluation.effectiveTier,
                status: succeeded ? .ok : (handback.isInterrupted ? .interrupted : .error),
                verified: verified,
                message: message,
                undoAvailable: succeeded && [.typeText, .axSetValue, .drag].contains(proposal.action.kind)
            )
            await eventBus?.publish(
                sessionId: config.sessionId,
                turnId: turnId,
                event: .toolResult(ToolResultPayload(callId: proposal.action.id, name: proposal.action.kind.rawValue, ok: succeeded, summary: message))
            )

            stepsExecuted += 1
            if looked == nil {
                // The top of the loop handles Stop and Pause, and looks again after a pause.
                if stopRequested || handback.isInterrupted { continue }
                let reason = (lookError as? AppError)?.userMessage ?? "Rot could not see the screen."
                runState = .failed
                let error = AppError(code: .captureFailed, userMessage: "Stopped after “\(proposal.intent)” because the result could not be checked. \(reason)")
                await emitError(turnId: turnId, error: error)
                return DriveRunSummary(runId: runId, state: .failed, stepsExecuted: stepsExecuted, message: error.userMessage)
            }
            currentObs = afterObs
            // Rot's own step opened what is now in front, with no hand on the mouse or keyboard since.
            if config.followsOwnSteps, succeeded, !handback.isInterrupted, !handback.hadInput(since: stepBegan),
               [.click, .doubleClick, .rightClick, .axPress, .browserClick, .hotkey, .browserNavigate].contains(proposal.action.kind),
               let opened = afterObs.frontmostBundleId?.lowercased() {
                approvedBundleIDs.insert(opened)
            }

            // 8. STUCK-LOOP RECOVERY
            if !handback.isInterrupted && !proposal.isZoomRequest && proposal.action.kind != .wait && proposal.action.kind != .screenshot {
                switch loopDetector.record(proposal: proposal, before: beforeObs, after: afterObs, succeeded: succeeded) {
                case .proceed:
                    break
                case .escalateLayer:
                    escalatedToPixel = true
                case .pauseForHelp(let reason):
                    let resumed = await waitWhilePaused(reason: reason)
                    if !resumed {
                        runState = .cancelled
                        return DriveRunSummary(runId: runId, state: .cancelled, stepsExecuted: stepsExecuted, message: reason)
                    }
                    loopDetector.reset()
                    currentObs = try await observe(stepIndex: stepsExecuted, previous: currentObs)
                }
            }
        }

        await eventSink.releaseAllInputs()
        runState = .pausedUser
        return DriveRunSummary(
            runId: runId,
            state: .pausedUser,
            stepsExecuted: stepsExecuted,
            message: "Step budget reached (\(config.maxSteps) steps)."
        )
    }

    public func pause(reason: String) async {
        pauseRequestedReason = reason
        handback.triggerPause(.manualPause)
        runState = .pausedUser
        await eventSink.releaseAllInputs()
        await uiReporter?.onRunStateChanged(.pausedUser, detail: reason)
    }

    public func resume() async {
        pauseRequestedReason = nil
        await handback.resumeArmed()
        runState = .running
        await uiReporter?.onRunStateChanged(.running, detail: "Resumed")
        if let cont = resumeContinuation {
            resumeContinuation = nil
            cont.resume(returning: true)
        }
    }

    public func stop() async {
        // Also covers a Stop that arrives while looking, or before the run it was meant for has started.
        if !running, looking || lookPending || runState == .queued { stopPending = true }
        stopRequested = true
        planning?.cancel()
        pauseRequestedReason = nil
        handback.triggerAbort(.manualStop)
        await eventSink.releaseAllInputs()
        runState = .cancelled
        await uiReporter?.onRunStateChanged(.cancelled, detail: "Stopped")
        if let cont = resumeContinuation {
            resumeContinuation = nil
            cont.resume(returning: false)
        }
    }

    // MARK: - Internal helpers

    private func handleInterruptSignal(_ signal: DriveInterruptSignal) async {
        await eventSink.releaseAllInputs()
        switch signal {
        case .emergencyChord, .manualStop:
            stopRequested = true
            planning?.cancel()
            runState = .cancelled
            await uiReporter?.onRunStateChanged(.cancelled, detail: "Emergency stop")
            if let cont = resumeContinuation {
                resumeContinuation = nil
                cont.resume(returning: false)
            }
        default:
            // This arrives a moment after the fact. A pause already resumed must not come back.
            guard handback.isInterrupted else { return }
            pauseRequestedReason = describe(signal)
            runState = .pausedUser
            await uiReporter?.onRunStateChanged(.pausedUser, detail: describe(signal))
        }
    }

    private func describe(_ signal: DriveInterruptSignal) -> String {
        switch signal {
        case .escape: "Paused (Escape pressed)"
        case .emergencyChord: "Aborted (Emergency hotkey)"
        case .userClick: "Paused (Mouse click detected)"
        case .userScroll: "Paused (Scroll detected)"
        case .userKey: "Paused (Keyboard input detected)"
        case .mouseNudge(let d): "Paused (Mouse moved \(Int(d.rounded())) pt)"
        case .secureInput: "Paused (Secure text input became active)"
        case .tapDisabled: "Paused (Event monitor disabled by macOS)"
        case .manualPause: "Paused"
        case .manualStop: "Stopped"
        case .voiceStop: "Paused (Voice stop)"
        }
    }

    /// Ends a pause the user's own input caused, once they are quiet and back where the task was.
    private func autoResume(_ id: UUID, quiet: TimeInterval, apps: Set<String>) async -> Bool {
        guard id == pauseID, resumeContinuation != nil else { return true }
        if handback.isInterrupted, !handback.isPausedByUserInput { return true }
        guard handback.isQuiet(for: quiet), await !eventSink.isSecureInputEnabled,
              let front = await axLayer.frontmostWindow()?.bundleId?.lowercased(), apps.contains(front),
              id == pauseID, resumeContinuation != nil else { return false }
        if handback.isInterrupted, await !handback.resumeIfQuiet(for: quiet) { return false }
        // Pause, Stop, Escape or more typing may have come in while re-arming. More typing just waits again.
        if handback.isInterrupted { return !handback.isPausedByUserInput }
        guard id == pauseID, !stopRequested, let cont = resumeContinuation else { return true }
        resumeContinuation = nil
        pauseRequestedReason = nil
        runState = .running
        await uiReporter?.onRunStateChanged(.running, detail: "Resumed")
        cont.resume(returning: true)
        return true
    }

    private func waitWhilePaused(reason: String, autoResumeApps: Set<String>? = nil) async -> Bool {
        runState = .pausedUser
        await eventSink.releaseAllInputs()
        await uiReporter?.onRunStateChanged(.pausedUser, detail: reason)
        let id = UUID(), began = Date(), goOnsBefore = goOns
        pauseID = id
        defer { pausedSeconds += Date().timeIntervalSince(began) }
        return await withCheckedContinuation { cont in
            if stopRequested {
                cont.resume(returning: false)
                return
            }
            if goOns != goOnsBefore {
                cont.resume(returning: true)
                return
            }
            self.resumeContinuation = cont
            if let quiet = config.autoResumeSeconds, let apps = autoResumeApps {
                Task { [weak self] in
                    while await self?.autoResume(id, quiet: quiet, apps: apps) == false {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
            }
            let timeoutNs = UInt64(config.pauseIdleTimeoutSeconds * 1_000_000_000)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                await self?.expirePause(id)
            }
        }
    }

    /// Only ends the pause this timer was started for, not a later one.
    private func expirePause(_ id: UUID) {
        if id == pauseID, let cont = resumeContinuation {
            resumeContinuation = nil
            stopRequested = true
            cont.resume(returning: false)
        }
    }

    private func waitForFront(_ bundleId: String?) async {
        for _ in 0..<25 where !stopRequested && !handback.isInterrupted {
            if await axLayer.frontmostWindow()?.bundleId?.lowercased() == bundleId { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func settle() async {
        guard config.settleMs > 0 else { return }
        guard config.adaptiveSettle else {
            try? await Task.sleep(for: .milliseconds(config.settleMs))
            return
        }
        let clock = ContinuousClock(), start = clock.now
        var last: UInt64?, since = start
        while !stopRequested && !handback.isInterrupted {
            let front = await axLayer.frontmostWindow()
            let signal = DriveCoordinateMath.fnv1a64("\(front?.pid ?? 0)|\(front?.windowTitle ?? "")|\(await axLayer.windowDigest())")
            let now = clock.now
            if signal != last { (last, since) = (signal, now) }
            if now - start >= .milliseconds(80) && now - since >= .milliseconds(120)
                || now - start >= .milliseconds(config.settleMs) { return }
            try? await Task.sleep(for: .milliseconds(min(30, config.settleMs)))
        }
    }

    private func controls(_ display: CGDirectDisplayID, _ bounds: CGRect) async -> [AXElementSnapshot] {
        lastLook = nil // The refs of any earlier look are about to be replaced.
        return await axLayer.snapshotElements(displayId: display, displayBoundsCG: bounds, maxNodes: 250,
                                       budget: Double(config.axBudgetMs) / 1_000)
    }

    private func observe(stepIndex: Int, previous: DriveObservation?) async throws -> DriveObservation {
        // Reading the controls needs the display first, so guess the last one and check the guess.
        let guess = config.concurrentObservation ? lastDisplay : nil
        let before = guess == nil ? nil : await axLayer.frontmostWindow()
        async let early: [AXElementSnapshot]? = {
            guard let guess else { return nil }
            return await self.controls(guess.id, guess.bounds)
        }()
        let frame = try await vision.capture(displayId: config.targetDisplayId, mode: config.screenContext)
        let guessed = await early
        let front = await axLayer.frontmostWindow()
        // The picture and the list of controls must describe the same app.
        if let shown = frame.envelope.bundleId?.lowercased(), let now = front?.bundleId?.lowercased(), shown != now {
            throw AppError(code: .captureFailed, userMessage: "The app in front changed while Rot was looking.", retryable: true)
        }
        let displayId = frame.envelope.displayId
        let bounds = frame.envelope.logicalFrameCG
        let axElements: [AXElementSnapshot]
        if let guessed, guess?.id == displayId, guess?.bounds == bounds, before?.pid == front?.pid, before?.windowTitle == front?.windowTitle {
            axElements = guessed
        } else {
            axElements = await controls(displayId, bounds)
        }
        lastDisplay = (displayId, bounds)
        return await assemble(stepIndex: stepIndex, previous: previous, front: front, frame: frame,
                              display: (displayId, bounds, frame.envelope.backingScaleFactor), axElements: axElements)
    }

    /// The controls without a picture, only while the same window is still in front. Nil means look properly.
    private func glance(stepIndex: Int, previous: DriveObservation) async -> DriveObservation? {
        func same(_ front: FrontmostWindowInfo?) -> Bool {
            front?.bundleId?.lowercased() == previous.frontmostBundleId?.lowercased() && front?.windowTitle == previous.windowTitle
        }
        let front = await axLayer.frontmostWindow()
        guard same(front) else { return nil }
        let axElements = await controls(previous.displayId, previous.displayBoundsCG)
        guard same(await axLayer.frontmostWindow()) else { return nil }
        return await assemble(stepIndex: stepIndex, previous: previous, front: front, frame: nil,
                              display: (previous.displayId, previous.displayBoundsCG, previous.backingScaleFactor), axElements: axElements)
    }

    private func assemble(
        stepIndex: Int,
        previous: DriveObservation?,
        front: FrontmostWindowInfo?,
        frame: CapturedFrame?,
        display: (id: CGDirectDisplayID, bounds: CGRect, scale: Double),
        axElements: [AXElementSnapshot]
    ) async -> DriveObservation {
        let secure = await eventSink.isSecureInputEnabled || (front?.isSecureInput ?? false)
        let browserOrigin: String?
        if let browserLayer, await browserLayer.isAttached {
            browserOrigin = await browserLayer.currentURLOrigin()
        } else {
            browserOrigin = nil
        }

        let screenHash = frame.map { DriveCoordinateMath.fnv1a64($0.jpegData) } ?? previous?.screenHash ?? 0
        let axDigest = axElements.map { "\($0.ref)|\($0.role)|\($0.label)|\($0.rect.x),\($0.rect.y)" }.joined(separator: "\n")
        let axHash = DriveCoordinateMath.fnv1a64(axDigest)
        let delta: Double
        if let previous {
            delta = (screenHash == previous.screenHash && axHash == previous.axHash) ? 0.0 : 1.0
        } else {
            delta = 1.0
        }

        let rawUIText = [
            front?.windowTitle ?? "",
            frame?.ocrSummary ?? "",
            axElements.prefix(120).map { "\($0.ref) [\($0.role)] \($0.label)" }.joined(separator: "\n")
        ].filter { !$0.isEmpty }.joined(separator: "\n")
        let fenced = DOMTextSanitizer.fenceUI(rawUIText, source: front?.bundleId ?? "desktop")

        let observation = DriveObservation(
            stepIndex: stepIndex,
            executionStatus: .ok,
            frontmostBundleId: front?.bundleId ?? frame?.envelope.bundleId,
            windowTitle: front?.windowTitle,
            urlOrigin: browserOrigin,
            isSecureInput: secure,
            displayId: display.id,
            displayBoundsCG: display.bounds,
            backingScaleFactor: display.scale,
            axElements: axElements,
            screenHash: screenHash,
            axHash: axHash,
            perceptualDelta: delta,
            fencedUIText: fenced.wrapped,
            jpegData: frame?.jpegData,
            frameEnvelope: frame?.envelope,
            excludedRects: await excludedRectsProvider?(display.id) ?? []
        )
        lastLook = (observation.observationId, front?.pid)
        return observation
    }

    private func chooseLayer(for proposal: DriveActionProposal, forcePixel: Bool) -> DriveLayer {
        if forcePixel { return .pixel }
        if let hint = proposal.layerHint { return hint }
        switch proposal.action.kind {
        case .openApp, .runShortcut:
            return .app
        case .axPress, .axSetValue:
            return .ax
        case .browserClick, .browserFill, .browserNavigate:
            return config.enableBrowserLayer && browserLayer != nil ? .browser : .pixel
        default:
            if proposal.targetRef != nil || proposal.axMenuPath != nil {
                return .ax
            }
            return .pixel
        }
    }

    private func execute(
        proposal: DriveActionProposal,
        layer: DriveLayer,
        observation: DriveObservation,
        resolvedElement: AXElementSnapshot?
    ) async -> Result<Void, AppError> {
        let isCancelled: @Sendable () -> Bool = { [handback] in
            handback.isInterrupted || Task.isCancelled
        }

        if isCancelled() {
            return .failure(AppError(code: .drivePaused, userMessage: "Drive paused before executing action."))
        }

        let action = proposal.action
        let displayId = action.displayId ?? observation.displayId
        let bounds = observation.displayBoundsCG
        let scale = observation.backingScaleFactor

        // AX and typing steps move no real pointer, but the agent cursor still goes to the control.
        let semantic = layer == .ax && [.axPress, .axSetValue].contains(action.kind)
        if semantic, let center = resolvedElement?.rect.center {
            let point = DriveCoordinateMath.cgPoint(for: center, in: bounds, backingScaleFactor: scale)
            await uiReporter?.onPointerGlide(to: point, displayId: displayId, durationMs: await glideMs(to: point))
            if action.kind == .axPress {
                await uiReporter?.onPointerPress(at: point, displayId: displayId, button: .left, clickCount: 1)
            }
            if isCancelled() {
                return .failure(AppError(code: .drivePaused, userMessage: "Drive paused before executing action."))
            }
        }

        do {
            switch action.kind {
            case .wait:
                try await Task.sleep(nanoseconds: UInt64(max(1, proposal.durationMs)) * 1_000_000)
                return .success(())
            case .screenshot, .done:
                return .success(())
            case .openApp:
                guard let bundle = action.targetAppBundleId else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Missing target app bundle ID."))
                }
                try await appLayer.openApp(bundleId: bundle)
                return .success(())
            case .runShortcut:
                guard let name = proposal.shortcutName else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Missing shortcut name."))
                }
                _ = try await appLayer.runShortcut(name: name, allowlist: config.allowedShortcuts)
                return .success(())
            case .browserNavigate:
                guard let urlStr = proposal.targetURL, let url = URL(string: urlStr) else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Invalid browser URL."))
                }
                if let browserLayer, await browserLayer.isAttached {
                    return await browserLayer.navigate(url: url)
                }
                try await appLayer.openURL(url)
                return .success(())
            case .browserClick:
                if let browserLayer, await browserLayer.isAttached {
                    let res = await browserLayer.click(ref: proposal.targetRef, label: action.axLabel, point: action.point)
                    if case .success = res { return res }
                }
                return await fallbackPointerClick(proposal: proposal, displayId: displayId, bounds: bounds, scale: scale, resolvedElement: resolvedElement, isCancelled: isCancelled)
            case .browserFill:
                if let browserLayer, await browserLayer.isAttached, let text = action.text {
                    let res = await browserLayer.fill(ref: proposal.targetRef, label: action.axLabel, text: text)
                    if case .success = res { return res }
                }
                guard let text = action.text else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Missing fill text."))
                }
                try await eventSink.typeText(text, preferClipboard: true, isCancelled: isCancelled)
                return .success(())
            case .axPress:
                if layer == .ax {
                    if let menu = proposal.axMenuPath, !menu.isEmpty {
                        return await axLayer.pressMenuPath(menu, pid: nil)
                    }
                    // A refusal is the answer. The model may ask for a click instead, which is checked again as a click.
                    return await axLayer.pressElement(ref: proposal.targetRef, label: action.axLabel, role: resolvedElement?.role ?? action.axRole, pid: nil)
                }
                return await fallbackPointerClick(proposal: proposal, displayId: displayId, bounds: bounds, scale: scale, resolvedElement: resolvedElement, isCancelled: isCancelled)
            case .axSetValue:
                guard let text = action.text else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Missing text value."))
                }
                // Never type into whatever happens to have the keyboard when the named field refuses.
                return await axLayer.setElementValue(text, ref: proposal.targetRef, label: action.axLabel, role: resolvedElement?.role ?? action.axRole, pid: nil)
            case .click, .doubleClick, .rightClick:
                return await fallbackPointerClick(proposal: proposal, displayId: displayId, bounds: bounds, scale: scale, resolvedElement: resolvedElement, isCancelled: isCancelled)
            case .move:
                let norm = action.point ?? resolvedElement?.rect.center
                guard let norm else { return .failure(AppError(code: .invalidInput, userMessage: "Missing move coordinate.")) }
                let pt = DriveCoordinateMath.cgPoint(for: norm, in: bounds, backingScaleFactor: scale)
                let ms = config.enableCursorGlide ? proposal.durationMs : 0
                await uiReporter?.onPointerGlide(to: pt, displayId: displayId, durationMs: ms)
                try await eventSink.moveCursor(to: pt, displayId: displayId, glideSteps: config.enableCursorGlide ? 8 : 1, durationMs: ms, isCancelled: isCancelled) { [uiReporter] sample in
                    Task { await uiReporter?.onCursorGlide(sample) }
                }
                return .success(())
            case .drag:
                guard let sNorm = action.point, let eNorm = proposal.endPoint else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Drag requires start and end points."))
                }
                let start = DriveCoordinateMath.cgPoint(for: sNorm, in: bounds, backingScaleFactor: scale)
                let end = DriveCoordinateMath.cgPoint(for: eNorm, in: bounds, backingScaleFactor: scale)
                await uiReporter?.onPointerGlide(to: start, displayId: displayId, durationMs: 0)
                await uiReporter?.onPointerPress(at: start, displayId: displayId, button: proposal.button, clickCount: 1)
                await uiReporter?.onPointerGlide(to: end, displayId: displayId, durationMs: proposal.durationMs)
                if isCancelled() { return .failure(AppError(code: .drivePaused, userMessage: "Drive paused before drag.")) }
                try await eventSink.drag(from: start, to: end, displayId: displayId, button: proposal.button, durationMs: proposal.durationMs, isCancelled: isCancelled)
                return .success(())
            case .scroll:
                let delta = action.signedScrollDelta
                let anchor = action.point.map { DriveCoordinateMath.cgPoint(for: $0, in: bounds, backingScaleFactor: scale) }
                if let anchor { await uiReporter?.onPointerGlide(to: anchor, displayId: displayId, durationMs: 0) }
                if isCancelled() { return .failure(AppError(code: .drivePaused, userMessage: "Drive paused before scroll.")) }
                try await eventSink.scroll(at: anchor, displayId: displayId, dx: delta.dx, dy: delta.dy, unit: proposal.scrollUnit, ticks: 5, isCancelled: isCancelled)
                return .success(())
            case .typeText:
                guard let text = action.text else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Missing text to type."))
                }
                try await eventSink.typeText(text, preferClipboard: true, isCancelled: isCancelled)
                return .success(())
            case .hotkey:
                guard let keys = action.keys, !keys.isEmpty else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Missing hotkey keys."))
                }
                let normalized = keys.map(ProviderActionDecoder.normalizeKeyName)
                let mods = normalized.filter { DriveActionValidator.allowedModifiers.contains($0) }
                let mainKeys = normalized.filter { !DriveActionValidator.allowedModifiers.contains($0) }
                guard let mainKey = mainKeys.first else {
                    return .failure(AppError(code: .invalidInput, userMessage: "Hotkey requires at least one non-modifier key."))
                }
                try await eventSink.pressHotkey(key: mainKey, modifiers: mods)
                return .success(())
            }
        } catch let appError as AppError {
            return .failure(appError)
        } catch {
            return .failure(AppError(code: .internalError, userMessage: "Action failed.", technicalDetail: error.localizedDescription))
        }
    }

    private func fallbackPointerClick(
        proposal: DriveActionProposal,
        displayId: CGDirectDisplayID,
        bounds: CGRect,
        scale: Double,
        resolvedElement: AXElementSnapshot?,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Result<Void, AppError> {
        guard let norm = (proposal.targetRef == nil ? nil : resolvedElement?.rect.center) ?? proposal.action.point else {
            return .failure(AppError(code: .groundingFailed, userMessage: "No coordinate or AX bounds available for click."))
        }
        let targetPt: CGPoint
        switch await axLayer.clickPoint(DriveCoordinateMath.cgPoint(for: norm, in: bounds, backingScaleFactor: scale), ref: proposal.targetRef) {
        case .success(let point): targetPt = point
        case .failure(let refusal): return .failure(refusal)
        }
        do {
            let ms = await glideMs(to: targetPt)
            await uiReporter?.onPointerGlide(to: targetPt, displayId: displayId, durationMs: ms)
            if config.enableCursorGlide {
                try await eventSink.moveCursor(to: targetPt, displayId: displayId, glideSteps: config.scaleGlideByDistance ? ms / 16 : 8, durationMs: ms, isCancelled: isCancelled) { [uiReporter] sample in
                    Task { await uiReporter?.onCursorGlide(sample) }
                }
            }
            if isCancelled() {
                return .failure(AppError(code: .drivePaused, userMessage: "Drive paused before click."))
            }
            let clickCount: Int
            if proposal.action.metadata["click_count"] == "3" {
                clickCount = 3
            } else if proposal.action.kind == .doubleClick {
                clickCount = 2
            } else {
                clickCount = 1
            }
            let button: DriveMouseButton = proposal.action.kind == .rightClick ? .right : proposal.button
            await uiReporter?.onPointerPress(at: targetPt, displayId: displayId, button: button, clickCount: clickCount)
            if isCancelled() {
                return .failure(AppError(code: .drivePaused, userMessage: "Drive paused before click."))
            }
            try await eventSink.click(at: targetPt, displayId: displayId, button: button, clickCount: clickCount, holdMs: 25)
            return .success(())
        } catch let appErr as AppError {
            return .failure(appErr)
        } catch {
            return .failure(AppError(code: .internalError, userMessage: "Pointer click failed.", technicalDetail: error.localizedDescription))
        }
    }

    private func glideMs(to point: CGPoint) async -> Int {
        guard config.scaleGlideByDistance else { return 180 }
        let from = await eventSink.currentMouseLocation
        return 120 + Int(min(1, hypot(point.x - from.x, point.y - from.y) / 1_200) * 140)
    }

    private func recordEntry(
        stepIndex: Int,
        layer: DriveLayer,
        proposal: DriveActionProposal,
        riskTier: RiskTier,
        status: DriveExecutionStatus,
        verified: Bool,
        message: String,
        undoAvailable: Bool = false
    ) async {
        let entry = DriveTimelineEntry(
            stepIndex: stepIndex,
            layer: layer,
            kind: proposal.action.kind,
            intent: proposal.intent,
            riskTier: riskTier,
            status: status,
            verified: verified,
            message: message,
            undoAvailable: undoAvailable
        )
        timeline.append(entry)
        await uiReporter?.onTimelineEntry(entry)
    }

    private func emitError(turnId: TurnID, error: AppError) async {
        await uiReporter?.onRunStateChanged(.failed, detail: error.userMessage)
        await eventBus?.publish(sessionId: config.sessionId, turnId: turnId, event: .turnError(error))
    }

    private func emitCancelled(turnId: TurnID, reason: String) async {
        await uiReporter?.onRunStateChanged(.cancelled, detail: reason)
        await eventBus?.publish(
            sessionId: config.sessionId,
            turnId: turnId,
            event: .turnCancelled(TurnCancelledPayload(turnId: turnId, reason: reason))
        )
    }
}
