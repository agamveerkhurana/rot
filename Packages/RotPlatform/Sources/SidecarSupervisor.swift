import RotCore
import Darwin
import Foundation

public struct SidecarConfig: Sendable, Equatable {
    public let executablePath: String
    public let arguments: [String]
    public let environment: [String: String]
    public let socketURL: URL
    public let workingDirectory: URL?
    public let maxRestartsInWindow: Int
    public let restartWindowSeconds: TimeInterval

    public init(
        executablePath: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        socketURL: URL,
        workingDirectory: URL? = nil,
        maxRestartsInWindow: Int = 3,
        restartWindowSeconds: TimeInterval = 60
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.socketURL = socketURL.standardizedFileURL
        self.workingDirectory = workingDirectory?.standardizedFileURL
        self.maxRestartsInWindow = maxRestartsInWindow
        self.restartWindowSeconds = restartWindowSeconds
    }
}

public enum SidecarState: Sendable, Equatable {
    case stopped
    case starting
    case running(pid: Int32)
    case crashed(code: Int32, retriesExhausted: Bool)
    case stopping
}

/// Supervises an optional sidecar over a 0600 Unix Domain Socket with:
/// - `POSIX_SPAWN_SETPGROUP` (kills entire process group including Python `resource_tracker`!)
/// - `stdin`-EOF death pact (parent `kill -9` closes pipe -> child exits immediately)
/// - `DispatchSource` exit monitoring + `waitpid` reaping + bounded backoff restarts.
public actor SidecarSupervisor {
    public let config: SidecarConfig
    private let logger: DiagnosticLogger
    private(set) public var state: SidecarState = .stopped
    private var childPid: Int32 = -1
    private var stdinWriteFD: Int32 = -1
    private var exitSource: DispatchSourceProcess?
    private var intentionalStop = false
    private var restartTimestamps: [Date] = []

    public init(config: SidecarConfig, logger: DiagnosticLogger = DiagnosticLogger(category: "sidecar")) {
        self.config = config
        self.logger = logger
    }

    public func start() throws {
        guard childPid <= 0 else { return }
        // Darwin sockaddr_un.sun_path holds at most 104 bytes including NUL terminator.
        guard config.socketURL.path.utf8.count < 104 else {
            throw AppError(
                code: .invalidInput,
                userMessage: "Unix domain socket path exceeds macOS 103-byte limit.",
                technicalDetail: "len=\(config.socketURL.path.utf8.count)"
            )
        }
        intentionalStop = false
        state = .starting

        let sockDir = config.socketURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: sockDir.path) {
            try FileManager.default.createDirectory(
                at: sockDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
        // Remove stale socket file before spawning.
        _ = unlink(config.socketURL.path)

        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            let err = errno
            state = .crashed(code: err, retriesExhausted: true)
            throw AppError(code: .sidecarFailed, userMessage: "Could not create sidecar death-pact pipe.", technicalDetail: "errno=\(err)")
        }
        let readEnd = pipeFDs[0]
        let writeEnd = pipeFDs[1]
        // Parent write end MUST be close-on-exec so no unrelated spawn holds it open.
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, readEnd, STDIN_FILENO)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&fileActions, readEnd)
        posix_spawn_file_actions_addclose(&fileActions, writeEnd)
        if let cwd = config.workingDirectory?.path {
            posix_spawn_file_actions_addchdir_np(&fileActions, cwd)
        }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attrs, 0)

        let argvStrings = [config.executablePath] + config.arguments
        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { cArgv.forEach { if let p = $0 { free(p) } } }

        var envMap: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "ROT_SIDECAR_SOCKET": config.socketURL.path
        ]
        for (k, v) in config.environment { envMap[k] = v }
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envMap.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cEnvp.forEach { if let p = $0 { free(p) } } }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, config.executablePath, &fileActions, &attrs, cArgv, cEnvp)
        // Parent no longer needs read end; keep write end alive until stop/exit.
        _ = close(readEnd)

        guard spawnStatus == 0 else {
            _ = close(writeEnd)
            state = .crashed(code: spawnStatus, retriesExhausted: true)
            throw AppError(
                code: .sidecarFailed,
                userMessage: "Could not launch optional local sidecar.",
                technicalDetail: "posix_spawn status=\(spawnStatus)"
            )
        }

        childPid = pid
        stdinWriteFD = writeEnd
        state = .running(pid: pid)
        logger.info("sidecar.started", detail: "pid=\(pid)")
        watchExit(of: pid)
    }

    private func watchExit(of pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
            let exitCode: Int32
            if (status & 0x7f) == 0 {
                exitCode = (status >> 8) & 0xff
            } else {
                exitCode = -(status & 0x7f)
            }
            source.cancel()
            Task { await self?.handleExit(pid: pid, code: exitCode) }
        }
        exitSource = source
        source.resume()
    }

    private func handleExit(pid: pid_t, code: Int32) async {
        guard childPid == pid else { return }
        closeWritePipe()
        exitSource = nil
        childPid = -1

        if intentionalStop {
            state = .stopped
            _ = unlink(config.socketURL.path)
            logger.info("sidecar.stopped", detail: "pid=\(pid)")
            return
        }

        let now = Date()
        restartTimestamps.removeAll { now.timeIntervalSince($0) > config.restartWindowSeconds }
        if restartTimestamps.count >= config.maxRestartsInWindow {
            state = .crashed(code: code, retriesExhausted: true)
            logger.error("sidecar.retries_exhausted", detail: "pid=\(pid) code=\(code)")
            return
        }

        let attempt = restartTimestamps.count
        restartTimestamps.append(now)
        state = .crashed(code: code, retriesExhausted: false)
        let backoffMs = Int(500 * pow(2.0, Double(attempt)))
        try? await Task.sleep(for: .milliseconds(backoffMs))
        guard !intentionalStop, childPid <= 0 else { return }
        try? start()
    }

    public func stop(graceMilliseconds: Int = 1500) async {
        intentionalStop = true
        guard childPid > 0 else {
            closeWritePipe()
            _ = unlink(config.socketURL.path)
            state = .stopped
            return
        }
        let pid = childPid
        state = .stopping
        // Closing stdin triggers the cooperative death-pact first.
        closeWritePipe()
        // Signal the entire process group (-pid) so helpers like resource_tracker exit too.
        _ = kill(-pid, SIGTERM)

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(graceMilliseconds))
        while ContinuousClock.now < deadline {
            if childPid <= 0 {
                _ = unlink(config.socketURL.path)
                state = .stopped
                return
            }
            if kill(-pid, 0) != 0 && errno == ESRCH {
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        if kill(-pid, 0) == 0 {
            _ = kill(-pid, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
        }
        exitSource?.cancel()
        exitSource = nil
        childPid = -1
        _ = unlink(config.socketURL.path)
        state = .stopped
    }

    private func closeWritePipe() {
        if stdinWriteFD >= 0 {
            _ = close(stdinWriteFD)
            stdinWriteFD = -1
        }
    }

    /// Connects briefly to verify the Unix Domain Socket accepts connections.
    public func pingSocket(timeoutMilliseconds: Int = 300) -> Bool {
        let sockPath = config.socketURL.path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }

        var tv = timeval(tv_sec: timeoutMilliseconds / 1000, tv_usec: Int32((timeoutMilliseconds % 1000) * 1000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(sockPath.utf8)
        guard utf8.count < maxLen else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in utf8.enumerated() {
                raw[i] = b
            }
            raw[utf8.count] = 0
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return rc == 0
    }
}
