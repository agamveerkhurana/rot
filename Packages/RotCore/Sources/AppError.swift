import Foundation

public enum AppErrorCode: String, Codable, Sendable {
    case permissionDenied = "permission_denied"
    case privacyBlocked = "privacy_blocked"
    case consentDenied = "consent_denied"
    case invalidInput = "invalid_input"
    case noProviderConfigured = "no_provider_configured"
    case providerUnavailable = "provider_unavailable"
    case providerRateLimited = "provider_rate_limited"
    case providerAuthFailed = "provider_auth_failed"
    case cancelled = "cancelled"
    case timeout = "timeout"
    case captureFailed = "capture_failed"
    case groundingFailed = "grounding_failed"
    case voiceFailed = "voice_failed"
    case storageFailed = "storage_failed"
    case sidecarFailed = "sidecar_failed"
    case securityViolation = "security_violation"
    case drivePaused = "drive_paused"
    case driveBlocked = "drive_blocked"
    case internalError = "internal_error"
}

/// Sanitized, structured application error — never swallows root causes or leaks secrets.
public struct AppError: Error, LocalizedError, Codable, Equatable, Sendable {
    public let code: AppErrorCode
    public let userMessage: String
    public let technicalDetail: String?
    public let retryable: Bool
    public let suggestedAction: String?

    public init(
        code: AppErrorCode,
        userMessage: String,
        technicalDetail: String? = nil,
        retryable: Bool = false,
        suggestedAction: String? = nil
    ) {
        self.code = code
        self.userMessage = Self.redact(userMessage)
        self.technicalDetail = technicalDetail.map(Self.redact)
        self.retryable = retryable
        self.suggestedAction = suggestedAction
    }

    public var errorDescription: String? { userMessage }

    private static let redactionPatterns: [NSRegularExpression] = {
        let patterns = [
            #"(?i)bearer\s+[A-Za-z0-9._\-+/=]+"#,
            #"\bsk-[A-Za-z0-9_\-]{12,}"#,
            #"\bAIza[A-Za-z0-9_\-]{20,}"#,
            #"\bxox[baprs]-[A-Za-z0-9_\-]{10,}"#,
            #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
            #"(?i)(api[_-]?key|token|secret|password)\s*[:=]\s*[^\s,;\"']+"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    public static func redact(_ input: String) -> String {
        var result = input
        for regex in redactionPatterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "[REDACTED]")
        }
        return result
    }
}
