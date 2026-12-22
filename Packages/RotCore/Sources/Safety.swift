import CoreGraphics
import Foundation
import Security

public enum RiskTier: Int, Codable, Comparable, CaseIterable, Sendable {
    case t0Read = 0
    case t1Reversible = 1
    case t2Sensitive = 2
    case t3Blocked = 3

    public static func < (lhs: RiskTier, rhs: RiskTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum DriveActionKind: String, Codable, Sendable {
    case click
    case doubleClick = "double_click"
    case rightClick = "right_click"
    case move
    case drag
    case scroll
    case typeText = "type_text"
    case hotkey
    case axPress = "ax_press"
    case axSetValue = "ax_set_value"
    case openApp = "open_app"
    case runShortcut = "run_shortcut"
    case browserClick = "browser_click"
    case browserFill = "browser_fill"
    case browserNavigate = "browser_navigate"
    case wait
    case screenshot
    case done
}

public struct DriveAction: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: DriveActionKind
    public let targetAppBundleId: String?
    public let targetRect: NormalizedRect?
    public let displayId: CGDirectDisplayID?
    public let point: NormalizedPoint?
    public let text: String?
    public let keys: [String]?
    public let scrollDelta: NormalizedPoint?
    public let axRole: String?
    public let axLabel: String?
    public let metadata: [String: String]
    public let declaredRisk: RiskTier

    public init(
        id: String = UUID().uuidString.lowercased(),
        kind: DriveActionKind,
        targetAppBundleId: String? = nil,
        targetRect: NormalizedRect? = nil,
        displayId: CGDirectDisplayID? = nil,
        point: NormalizedPoint? = nil,
        text: String? = nil,
        keys: [String]? = nil,
        scrollDelta: NormalizedPoint? = nil,
        axRole: String? = nil,
        axLabel: String? = nil,
        metadata: [String: String] = [:],
        declaredRisk: RiskTier = .t1Reversible
    ) {
        self.id = id
        self.kind = kind
        self.targetAppBundleId = targetAppBundleId
        self.targetRect = targetRect
        self.displayId = displayId
        self.point = point
        self.text = text
        self.keys = keys
        self.scrollDelta = scrollDelta
        self.axRole = axRole
        self.axLabel = axLabel
        self.metadata = metadata
        self.declaredRisk = declaredRisk
    }
}

public struct RiskEvaluation: Codable, Equatable, Sendable {
    public let effectiveTier: RiskTier
    public let requiresConfirmation: Bool
    public let allowed: Bool
    public let reasons: [String]

    public init(effectiveTier: RiskTier, requiresConfirmation: Bool, allowed: Bool, reasons: [String]) {
        self.effectiveTier = effectiveTier
        self.requiresConfirmation = requiresConfirmation
        self.allowed = allowed
        self.reasons = reasons
    }
}

/// Deterministic strictest-wins risk evaluator shared across Drive and MCP tool calls.
public struct RiskPolicy: Sendable {
    public static let defaultOwnBundleIDs: Set<String> = [
        "io.github.agamveerkhurana.rot",
        "io.github.agamveerkhurana.rot.app",
        "io.github.agamveerkhurana.rot.client",
        "io.github.agamveerkhurana.rot.brain"
    ]

    public static let defaultBlockedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "com.apple.securityagent",
        "com.apple.coreservicesuiagent",
        "com.bitwarden.desktop"
    ]

    private static let sensitiveTerms: [String] = [
        "submit", "purchase", "buy now", "checkout", "pay", "payment",
        "transfer", "wire", "send email", "send message", "publish",
        "delete", "remove permanently", "erase", "empty trash",
        "reset", "format", "rm -rf", "sudo "
    ]

    private static let blockedCredentialTerms: [String] = [
        "password", "passcode", "seed phrase", "recovery key",
        "private key", "one-time code", "verification code", "2fa", "totp"
    ]

    public let ownBundleIDs: Set<String>
    public let blockedBundleIDs: Set<String>

    public init(
        ownBundleIDs: Set<String> = Self.defaultOwnBundleIDs,
        blockedBundleIDs: Set<String> = Self.defaultBlockedBundleIDs
    ) {
        self.ownBundleIDs = Set(ownBundleIDs.map { $0.lowercased() })
        self.blockedBundleIDs = Set(blockedBundleIDs.map { $0.lowercased() })
    }

    public func evaluate(
        _ action: DriveAction,
        isUnattended: Bool = false,
        maxUnattendedTier: RiskTier = .t0Read,
        isSecureInputActive: Bool = false
    ) -> RiskEvaluation {
        var tier = max(action.declaredRisk, baselineTier(for: action.kind))
        var reasons: [String] = []

        if let bundle = action.targetAppBundleId?.lowercased() {
            if ownBundleIDs.contains(bundle) {
                tier = max(tier, .t3Blocked)
                reasons.append("Anti-self-click blocked target \(bundle)")
            }
            if blockedBundleIDs.contains(bundle) {
                tier = max(tier, .t3Blocked)
                reasons.append("Blocked sensitive application \(bundle)")
            }
            if bundle == "com.apple.systempreferences" || bundle == "com.apple.systemsettings" {
                tier = max(tier, .t2Sensitive)
                reasons.append("System Settings mutation requires explicit confirmation")
            }
        }

        if isSecureInputActive && (action.kind == .typeText || action.kind == .browserFill || action.kind == .axSetValue) {
            tier = max(tier, .t3Blocked)
            reasons.append("Secure text input is active")
        }

        let inspected = [
            action.axLabel ?? "",
            action.text ?? "",
            action.metadata["url"] ?? "",
            action.metadata["title"] ?? ""
        ].joined(separator: " ").lowercased()

        if let role = action.axRole?.lowercased(), role.contains("secure") {
            tier = max(tier, .t3Blocked)
            reasons.append("Refusing to interact with secure credential field")
        }

        if Self.blockedCredentialTerms.contains(where: { inspected.contains($0) }) &&
            (action.kind == .typeText || action.kind == .browserFill || action.kind == .axSetValue) {
            tier = max(tier, .t3Blocked)
            reasons.append("Refusing credential/secret entry")
        }

        if Self.sensitiveTerms.contains(where: { inspected.contains($0) }) && tier < .t2Sensitive {
            tier = .t2Sensitive
            reasons.append("Action text/label matches sensitive operation")
        }

        if action.kind == .runShortcut && tier < .t2Sensitive {
            tier = .t2Sensitive
            reasons.append("Shortcut execution requires confirmation")
        }

        if tier == .t3Blocked {
            return RiskEvaluation(effectiveTier: .t3Blocked, requiresConfirmation: false, allowed: false, reasons: reasons)
        }

        if isUnattended {
            if tier >= .t2Sensitive || tier > maxUnattendedTier {
                reasons.append("Unattended execution capped at \(maxUnattendedTier)")
                return RiskEvaluation(effectiveTier: tier, requiresConfirmation: false, allowed: false, reasons: reasons)
            }
        }

        let needsConfirm = tier >= .t2Sensitive
        return RiskEvaluation(effectiveTier: tier, requiresConfirmation: needsConfirm, allowed: true, reasons: reasons)
    }

    public func evaluateTool(
        declaredTier: RiskTier,
        isUnattended: Bool = false,
        maxUnattendedTier: RiskTier = .t0Read
    ) -> RiskEvaluation {
        if declaredTier == .t3Blocked {
            return RiskEvaluation(effectiveTier: .t3Blocked, requiresConfirmation: false, allowed: false, reasons: ["Tool is blocked"])
        }
        if isUnattended && (declaredTier >= .t2Sensitive || declaredTier > maxUnattendedTier) {
            return RiskEvaluation(
                effectiveTier: declaredTier,
                requiresConfirmation: false,
                allowed: false,
                reasons: ["Unattended tool call exceeds cap \(maxUnattendedTier)"]
            )
        }
        return RiskEvaluation(
            effectiveTier: declaredTier,
            requiresConfirmation: declaredTier >= .t2Sensitive,
            allowed: true,
            reasons: []
        )
    }

    private func baselineTier(for kind: DriveActionKind) -> RiskTier {
        switch kind {
        case .screenshot, .wait, .move, .done:
            return .t0Read
        case .click, .doubleClick, .rightClick, .drag, .scroll, .typeText, .hotkey,
             .axPress, .axSetValue, .openApp, .browserClick, .browserFill, .browserNavigate:
            return .t1Reversible
        case .runShortcut:
            return .t2Sensitive
        }
    }
}

/// Randomized nonce delimiter + bidi/zero-width scrubber shared across Drive & MCP outputs.
public enum UntrustedFence {
    public static func sanitize(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Strip bidi overrides/isolates, zero-width chars, BOM, and unsafe C0 controls (keep \t, \n, \r).
            if (0x200B...0x200F).contains(v) ||
                (0x202A...0x202E).contains(v) ||
                (0x2060...0x2069).contains(v) ||
                v == 0xFEFF ||
                v == 0x061C ||
                (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) ||
                v == 0x7F {
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    public static func wrap(_ raw: String, source: String) -> (wrapped: String, nonce: String) {
        let nonce = randomNonceHex(byteCount: 16)
        return wrap(raw, source: source, nonce: nonce)
    }

    public static func wrap(_ raw: String, source: String, nonce: String) -> (wrapped: String, nonce: String) {
        let safeSource = sanitize(source)
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "")
        let tag = "untrusted_data_\(nonce)"
        let cleaned = sanitize(raw)
            .replacingOccurrences(of: "</\(tag)>", with: "[neutralized_end_tag]")
            .replacingOccurrences(of: "<\(tag)", with: "[neutralized_start_tag")
        let wrapped = """
        <\(tag) source="\(safeSource)">
        \(cleaned)
        </\(tag)>
        """
        return (wrapped, nonce)
    }

    public static func randomNonceHex(byteCount: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: max(8, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// Browser windows need an independently checked web origin before screen use.
public enum ScreenSource {
    public static let blockedBundles = RiskPolicy.defaultBlockedBundleIDs.union([
        "com.dashlane.dashlane", "com.lastpass.lastpass"
    ])
    /// Rot may look here to show the way ("where do I turn on Bluetooth?"), but never clicks or types here.
    public static let lookOnlyBundles: Set<String> = ["com.apple.systempreferences", "com.apple.systemsettings"]

    public static func isBrowser(_ bundleID: String) -> Bool {
        let name = bundleID.lowercased()
        return ["com.apple.safari", "com.google.chrome", "org.mozilla.firefox", "com.microsoft.edgemac",
                "com.brave.browser", "company.thebrowser.browser", "com.operasoftware.opera",
                "com.vivaldi.vivaldi", "org.chromium.chromium", "com.kagi.kagimacos",
                "com.duckduckgo.macos.browser", "app.zen-browser.zen"].contains {
            name == $0 || name.hasPrefix($0 + ".")
        } || name.contains("browser") || name == "com.apple.safaritechnologypreview"
    }
}

public extension ScreenSource {
    /// Compares the Accessibility title of a window with its window-list title. Browsers add their own name to the
    /// first ("Page - Google Chrome - Sam"), and some apps leave one empty. A different page must still not match.
    static func titlesMatch(_ first: String?, _ second: String?, bundleID: String) -> Bool {
        let first = first ?? "", second = second ?? ""
        if first == second { return true }
        if first.isEmpty || second.isEmpty { return !isBrowser(bundleID) }
        let (short, long) = first.count < second.count ? (first, second) : (second, first)
        return [" - ", " \u{2013} ", " \u{2014} "].contains { long.hasPrefix(short + $0) }
    }
}

/// Only the identity of a source, without selected text, clipboard or OCR.
public struct AmbientOrigin: Sendable, Equatable {
    public let bundleId: String
    public let processID: pid_t?
    public let windowTitle: String?
    public let document: String?
    public let browserURL: String?

    public init(bundleId: String, processID: pid_t?, windowTitle: String?, document: String?, browserURL: String?) {
        self.bundleId = bundleId
        self.processID = processID
        self.windowTitle = windowTitle
        self.document = document
        self.browserURL = browserURL
    }

    /// The same app, on the same page. Titles change by themselves (a spinner, an unread count), so they don't count.
    public func isSamePlace(as other: AmbientOrigin?) -> Bool {
        guard let other else { return false }
        return bundleId == other.bundleId && processID == other.processID && browserURL == other.browserURL
    }
}
