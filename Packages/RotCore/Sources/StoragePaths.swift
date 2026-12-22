import Darwin
import Foundation

/// Single canonical storage layout for Rot (C2).
/// Never stores live runtime state in `~/Documents`.
public struct StoragePaths: Equatable, Sendable {
    public let rootDirectory: URL
    public let cachesDirectory: URL

    public init(
        rootDirectory: URL,
        cachesDirectory: URL
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.cachesDirectory = cachesDirectory.standardizedFileURL
    }

    public static func resolved(environment: [String: String] = ProcessInfo.processInfo.environment) -> StoragePaths {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        var root = home.appendingPathComponent("Library/Application Support/Rot", isDirectory: true)
        var caches = home.appendingPathComponent("Library/Caches/Rot", isDirectory: true)
        #if DEBUG
        if let override = environment["ROT_STATE"], !override.isEmpty {
            root = URL(fileURLWithPath: override, isDirectory: true)
        }
        if let override = environment["ROT_CACHE"], !override.isEmpty {
            caches = URL(fileURLWithPath: override, isDirectory: true)
        }
        #endif
        return StoragePaths(rootDirectory: root, cachesDirectory: caches)
    }

    public static func testRoot(name: String = UUID().uuidString.lowercased()) -> StoragePaths {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/RotTest/\(name)", isDirectory: true)
        return StoragePaths(
            rootDirectory: base.appendingPathComponent("state", isDirectory: true),
            cachesDirectory: base.appendingPathComponent("cache", isDirectory: true)
        )
    }

    public var databaseURL: URL { rootDirectory.appendingPathComponent("rot.sqlite") }
    public var lockFileURL: URL { rootDirectory.appendingPathComponent("app.lock") }
    public var sidecarSocketURL: URL { rootDirectory.appendingPathComponent("sidecar.sock") }
    public var logsDirectory: URL { rootDirectory.appendingPathComponent("logs", isDirectory: true) }
    public var modelsCacheDirectory: URL { cachesDirectory.appendingPathComponent("models", isDirectory: true) }

    public var isInsideDocuments: Bool {
        let docs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .standardizedFileURL.path
        let rootPath = rootDirectory.path
        return rootPath == docs || rootPath.hasPrefix(docs + "/")
    }

    /// Creates required directories and locks their permissions to owner-only (0700).
    public func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [rootDirectory, logsDirectory, cachesDirectory, modelsCacheDirectory] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: 0o700)]
                )
            }
            if chmod(dir.path, 0o700) != 0 {
                let code = errno
                throw AppError(
                    code: .storageFailed,
                    userMessage: "Failed to secure Rot storage directory permissions.",
                    technicalDetail: "chmod(0700) failed on \(dir.lastPathComponent) errno=\(code)"
                )
            }
        }
    }
}
