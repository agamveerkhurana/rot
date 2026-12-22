import Foundation

/// Content-level secret scanner and path policy shared by DocumentVault, ContextAssembler,
/// BrowserPageCache, WebResearchService, and MCPRegistry.
public enum SecretRedactor {
    private static let patterns: [NSRegularExpression] = {
        let raw = [
            #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
            #"(?i)authorization\s*:\s*bearer\s+[A-Za-z0-9._\-+/=]{10,}"#,
            #"(?i)\bbearer\s+[A-Za-z0-9._\-+/=]{20,}"#,
            #"\bsk-ant-[A-Za-z0-9_\-]{12,}"#,
            #"\bsk-[A-Za-z0-9_\-]{16,}"#,
            #"\bAIza[0-9A-Za-z_\-]{20,}"#,
            #"\bAKIA[0-9A-Z]{16}\b"#,
            #"\bASIA[0-9A-Z]{16}\b"#,
            #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
            #"\bxox[baprs]-[A-Za-z0-9_\-]{10,}"#,
            #"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"#,
            #"(?i)(api[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|password|passwd|private[_-]?key)\s*[:=]\s*['\"]?[^\s,;\"']{8,}['\"]?"#
        ]
        return raw.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    public struct RedactionResult: Equatable, Sendable {
        public let text: String
        public let redactedCount: Int

        public init(text: String, redactedCount: Int) {
            self.text = text
            self.redactedCount = redactedCount
        }
    }

    /// Redacts likely credentials and private keys from text while returning the count scrubbed.
    public static func redact(_ input: String) -> RedactionResult {
        guard !input.isEmpty else {
            return RedactionResult(text: input, redactedCount: 0)
        }
        var current = input
        var total = 0
        for regex in patterns {
            let fullRange = NSRange(current.startIndex..<current.endIndex, in: current)
            let matches = regex.numberOfMatches(in: current, options: [], range: fullRange)
            if matches > 0 {
                total += matches
                current = regex.stringByReplacingMatches(
                    in: current,
                    options: [],
                    range: fullRange,
                    withTemplate: "[REDACTED_SECRET]"
                )
            }
        }
        return RedactionResult(text: current, redactedCount: total)
    }

    private static let blockedDirectories: Set<String> = [
        ".ssh", ".aws", ".kube", ".gnupg", "keychains",
        "node_modules", ".git", ".build", "__pycache__", ".venv", "venv"
    ]

    private static let blockedExactFilenames: Set<String> = [
        ".env", "id_rsa", "id_ed25519", "id_dsa", "id_ecdsa",
        "authorized_keys", "known_hosts", "kubeconfig", "credentials",
        "credentials.json", "service-account.json", "cookies.sqlite",
        "cookies.sqlite-wal", "cookies.sqlite-shm", "login data", "web data",
        "key4.db", "netrc", ".netrc", ".pypirc", ".npmrc"
    ]

    private static let blockedExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "kdbx", "keychain", "keychain-db", "mobileprovision"
    ]

    /// Evaluates whether a path component or relative path should be refused as sensitive/excluded.
    /// Deliberately allows ordinary code files like `auth_service.py`, `token_bucket.rs`, `oauth_client.swift`.
    public static func isBlockedPath(_ relativeComponents: [String]) -> Bool {
        for raw in relativeComponents {
            let lower = raw.lowercased()
            if blockedDirectories.contains(lower) {
                return true
            }
            if lower == ".env" || lower.hasPrefix(".env.") {
                return true
            }
            if blockedExactFilenames.contains(lower) {
                return true
            }
            if lower.hasPrefix("id_rsa") || lower.hasPrefix("id_ed25519") || lower.hasPrefix("id_ecdsa") || lower.hasPrefix("id_dsa") {
                return true
            }
            if lower.contains("cookies.sqlite") {
                return true
            }
            let ext = (lower as NSString).pathExtension
            if blockedExtensions.contains(ext) {
                return true
            }
        }
        return false
    }

    public static func isBlockedAbsolutePath(_ path: String) -> Bool {
        let components = (path as NSString).pathComponents.filter { $0 != "/" }
        return isBlockedPath(components)
    }
}
