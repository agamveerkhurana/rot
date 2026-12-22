import CryptoKit
import RotCore
import Foundation
import Security

public protocol SecretStoring: Sendable {
    func set(account: String, secret: String) async throws
    func get(account: String) async throws -> String?
    func delete(account: String) async throws
    func contains(account: String) async -> Bool
    func listAccounts() async throws -> [String]
}

/// Real macOS Keychain secret store — never writes plaintext API keys or tokens to disk.
public actor KeychainVault: SecretStoring {
    public let service: String

    public init(service: String = "io.github.agamveerkhurana.rot") {
        self.service = service
    }

    public func set(account: String, secret: String) throws {
        guard !account.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "Secret account name cannot be empty.")
        }
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw AppError(
                code: .storageFailed,
                userMessage: "Failed to update secret in macOS Keychain.",
                technicalDetail: "SecItemUpdate OSStatus=\(updateStatus)"
            )
        }

        var addQuery = query
        for (k, v) in attributes { addQuery[k] = v }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw AppError(
                code: .storageFailed,
                userMessage: "Failed to save secret in macOS Keychain.",
                technicalDetail: "SecItemAdd OSStatus=\(addStatus)"
            )
        }
    }

    public func get(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw AppError(
                code: .storageFailed,
                userMessage: "Failed to read secret from macOS Keychain.",
                technicalDetail: "SecItemCopyMatching OSStatus=\(status)"
            )
        }
        return value
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppError(
                code: .storageFailed,
                userMessage: "Failed to delete secret from macOS Keychain.",
                technicalDetail: "SecItemDelete OSStatus=\(status)"
            )
        }
    }

    public func contains(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    public func listAccounts() throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess, let list = items as? [[String: Any]] else {
            throw AppError(
                code: .storageFailed,
                userMessage: "Failed to list Keychain accounts.",
                technicalDetail: "SecItemCopyMatching(list) OSStatus=\(status)"
            )
        }
        return list.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }
}

/// Strictly for unit tests & UI previews — never persists secrets to disk.
public actor InMemorySecretStore: SecretStoring {
    private var storage: [String: String] = [:]

    public init(seed: [String: String] = [:]) {
        self.storage = seed
    }

    public func set(account: String, secret: String) throws {
        guard !account.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "Secret account name cannot be empty.")
        }
        storage[account] = secret
    }

    public func get(account: String) throws -> String? {
        storage[account]
    }

    public func delete(account: String) throws {
        storage.removeValue(forKey: account)
    }

    public func contains(account: String) -> Bool {
        storage[account] != nil
    }

    public func listAccounts() throws -> [String] {
        storage.keys.sorted()
    }
}

/// Equality tags stay local to this process. Neither keys nor stable fingerprints
/// belong in event payloads, diagnostic messages or session grants.
public enum SessionIdentity {
    private static let salt = SymmetricKey(size: .bits256)

    public static func tag(_ value: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: salt)
        return Data(mac).base64EncodedString()
    }
}
