import RotCore
import Darwin
import Foundation

/// Non-blocking exclusive `flock` single-instance lock eliminating duplicate app launches.
public final class SingleInstanceLock: @unchecked Sendable {
    public let url: URL
    private let mutex = NSLock()
    private var fd: Int32

    private init(url: URL, fd: Int32) {
        self.url = url
        self.fd = fd
    }

    /// Returns a held lock, or `nil` if another live instance currently owns it.
    public static func acquire(at url: URL) throws -> SingleInstanceLock? {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }

        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let code = errno
            throw AppError(
                code: .storageFailed,
                userMessage: "Could not open single-instance lock file.",
                technicalDetail: "open failed errno=\(code)"
            )
        }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK || code == EAGAIN {
                return nil
            }
            throw AppError(
                code: .storageFailed,
                userMessage: "Could not acquire single-instance lock.",
                technicalDetail: "flock failed errno=\(code)"
            )
        }

        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        let pidLine = "\(getpid())\n"
        pidLine.withCString { ptr in
            _ = write(fd, ptr, strlen(ptr))
        }
        return SingleInstanceLock(url: url, fd: fd)
    }

    public func release() {
        mutex.lock()
        defer { mutex.unlock() }
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        _ = close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}
