import RotCore
import RotPlatform
import Darwin
import Foundation

/// Abstract line-delimited JSON transport over Unix Domain Socket (mockable in tests).
public protocol LocalSidecarTransport: Sendable {
    func ensureRunning() async throws
    func sendStream(
        requestJSONLine: Data,
        requestId: String
    ) -> AsyncThrowingStream<Data, Error>
    func sendCancel(targetId: String) async
    func unload() async
}

/// Synchronize shutdown with close so cancellation cannot interrupt a reused descriptor.
private final class SidecarSocket: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1

    func register(_ socket: Int32) { lock.withLock { fd = socket } }
    func interrupt() { lock.withLock { if fd >= 0 { _ = shutdown(fd, SHUT_RDWR) } } }
    func release() { lock.withLock { _ = close(fd); fd = -1 } }
}

/// Concrete AF_UNIX `0600` line-delimited JSON transport wrapping `RotPlatform.SidecarSupervisor`.
public actor UnixSocketSidecarTransport: LocalSidecarTransport {
    private let supervisor: SidecarSupervisor
    private let socketURL: URL
    private let startupWaitMilliseconds: Int

    public init(supervisor: SidecarSupervisor, socketURL: URL, startupWaitMilliseconds: Int = 4000) {
        self.supervisor = supervisor
        self.socketURL = socketURL.standardizedFileURL
        self.startupWaitMilliseconds = startupWaitMilliseconds
    }

    public func ensureRunning() async throws {
        if await supervisor.pingSocket(timeoutMilliseconds: 150) {
            return
        }
        try await supervisor.start()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(startupWaitMilliseconds))
        while ContinuousClock.now < deadline {
            if await supervisor.pingSocket(timeoutMilliseconds: 150) {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw AppError(
            code: .sidecarFailed,
            userMessage: "Local MLX sidecar failed to start in time.",
            technicalDetail: "UDS socket did not become ready"
        )
    }

    public nonisolated func sendStream(
        requestJSONLine: Data,
        requestId: String
    ) -> AsyncThrowingStream<Data, Error> {
        let socketPath = socketURL.path
        return AsyncThrowingStream { continuation in
            let socket = SidecarSocket()
            let work = Task.detached(priority: .userInitiated) {
                do {
                    try Task.checkCancellation()
                    // The first answer also reads the model from disk, which can take over a minute.
                    let fd = try Self.connectUDS(path: socketPath, timeoutSeconds: 240)
                    socket.register(fd)
                    defer { socket.release() }

                    try Task.checkCancellation()
                    try Self.writeAll(fd: fd, data: requestJSONLine)

                    var buffer = Data()
                    var received = 0
                    var chunk = [UInt8](repeating: 0, count: 4096)
                    while !Task.isCancelled {
                        let count = chunk.withUnsafeMutableBytes { ptr in
                            Darwin.read(fd, ptr.baseAddress, ptr.count)
                        }
                        if count == 0 {
                            break
                        }
                        if count < 0 {
                            if errno == EINTR { continue }
                            if errno == EAGAIN || errno == EWOULDBLOCK {
                                throw AppError(code: .timeout, userMessage: "Local MLX sidecar timed out.", retryable: true)
                            }
                            throw AppError(code: .sidecarFailed, userMessage: "Local MLX stream read failed.", technicalDetail: "errno=\(errno)")
                        }
                        received += count
                        guard received <= 4 * 1024 * 1024 else {
                            throw AppError(code: .sidecarFailed, userMessage: "Local response exceeded the size limit.")
                        }
                        buffer.append(contentsOf: chunk[0..<count])
                        while let newline = buffer.firstIndex(of: 0x0A) {
                            let line = Data(buffer[..<newline])
                            buffer.removeSubrange(...newline)
                            if !line.isEmpty {
                                continuation.yield(line)
                                // The worker keeps the connection open for more requests, so waiting for it to
                                // close would hold a finished answer until the read timed out.
                                if Self.isFinalFrame(line) {
                                    continuation.finish()
                                    return
                                }
                            }
                        }
                    }
                    if Task.isCancelled {
                        continuation.finish(throwing: AppError(code: .cancelled, userMessage: "Cancelled."))
                        return
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // The client owns the cancel message. A normal EOF must not send one.
            continuation.onTermination = { _ in work.cancel(); socket.interrupt() }
        }
    }

    static func isFinalFrame(_ line: Data) -> Bool {
        let type = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["type"] as? String
        return type == "health" || type == "done" || type == "cancelled" || type == "error"
    }

    public func sendCancel(targetId: String) async {
        let payload: [String: Any] = [
            "id": UUID().uuidString.lowercased(),
            "op": "cancel",
            "target_id": targetId
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        data.append(0x0A)
        try? Self.fireAndForget(path: socketURL.path, data: data)
    }

    public func unload() async {
        let payload: [String: Any] = [
            "id": UUID().uuidString.lowercased(),
            "op": "unload"
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        data.append(0x0A)
        try? Self.fireAndForget(path: socketURL.path, data: data)
    }

    private static func connectUDS(path: String, timeoutSeconds: Int) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AppError(code: .sidecarFailed, userMessage: "Could not open UDS socket.", technicalDetail: "errno=\(errno)")
        }
        var enabled: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8)
        guard utf8.count < maxLen else {
            _ = close(fd)
            throw AppError(code: .invalidInput, userMessage: "UDS socket path exceeds 103 bytes.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, byte) in utf8.enumerated() {
                raw[i] = byte
            }
            raw[utf8.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            _ = close(fd)
            throw AppError(code: .sidecarFailed, userMessage: "Could not connect to local MLX sidecar.", technicalDetail: "errno=\(err)")
        }
        return fd
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    throw AppError(code: .sidecarFailed, userMessage: "Failed sending request to local MLX sidecar.", technicalDetail: "errno=\(errno)")
                }
                sent += n
            }
        }
    }

    private static func fireAndForget(path: String, data: Data) throws {
        let fd = try connectUDS(path: path, timeoutSeconds: 1)
        defer { _ = close(fd) }
        try writeAll(fd: fd, data: data)
    }
}

/// Lazy optional offline MLX backend speaking line-delimited JSON over AF_UNIX (`0600`).
/// Never auto-launched unless `PrivacyMode.localOnly` or explicit offline fallback is chosen.
public final class LocalMLXSidecarClient: BrainProviderClient, @unchecked Sendable {
    public let provider: ProviderKind = .localMLX
    public let defaultCoordFormat: CoordFormat = .xy1000
    private let transport: LocalSidecarTransport

    public init(transport: LocalSidecarTransport) {
        self.transport = transport
    }

    private struct Health: Decodable {
        struct Capabilities: Decodable {
            let version, max_messages, max_text_chars, max_image_bytes, max_tokens, max_prompt_tokens, max_in_flight: Int
            let roles, models: [String]
        }
        let id, type: String
        let capabilities: Capabilities
    }

    private static let version = 1
    private static let maxTokens = 2048
    private static let maxMessages = 32
    private static let maxCharacters = 100_000
    private static let maxImage = 12 * 1024 * 1024
    private static let unsupported = AppError(code: .invalidInput,
        userMessage: "The local model can’t handle this request. Try a shorter text question.")

    private func checkCapabilities(role: ModelRole, model: String) async throws {
        let id = UUID().uuidString
        var query = try JSONSerialization.data(withJSONObject: ["id": id, "op": "health"])
        query.append(0x0A)
        for try await line in transport.sendStream(requestJSONLine: query, requestId: id) {
            guard let reply = try? JSONDecoder().decode(Health.self, from: line),
                  reply.type == "health", reply.id == id else { throw Self.unsupported }
            let caps = reply.capabilities
            guard caps.version == Self.version, caps.roles.contains(role.rawValue), caps.models.contains(model),
                  caps.max_tokens >= Self.maxTokens, caps.max_messages >= Self.maxMessages,
                  caps.max_text_chars >= Self.maxCharacters, caps.max_image_bytes >= Self.maxImage,
                  caps.max_prompt_tokens > 0, caps.max_in_flight > 0 else { throw Self.unsupported }
            return
        }
        try Task.checkCancellation()
        throw Self.unsupported
    }

    public static func encodeGenerateFrame(requestId: String, request: BrainProviderRequest) throws -> Data {
        // Matches MAX_TOKENS_CAP in Sidecar/rot_mlx/protocol.py. Never
        // truncate a request to fit the local generation limit.
        guard (1...maxTokens).contains(request.maxOutputTokens) else {
            throw AppError(code: .invalidInput, userMessage: "This request exceeds the local model’s 2,048-token limit. Ask for a shorter text explanation.")
        }
        let model = request.modelId.isEmpty ? ProviderDefaults.localMLXDefault : request.modelId
        guard (1...128).contains(requestId.unicodeScalars.count),
              request.role != .drive,
              (0...2).contains(request.temperature ?? 0.1),
              request.messages.count <= maxMessages else { throw unsupported }
        var messages: [[String: String]] = []
        let system = [request.systemPrompt, TextTools.instructions(for: request.tools)].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if !system.isEmpty {
            messages.append(["role": "system", "content": system])
        }
        var imageB64: String?
        var imageMime: String?
        for msg in request.messages {
            messages.append(["role": msg.role.rawValue, "content": msg.text])
            if let data = msg.imageData {
                guard imageB64 == nil, !data.isEmpty, data.count <= maxImage else { throw unsupported }
                imageB64 = data.base64EncodedString(options: [])
                imageMime = msg.imageMimeType ?? "image/jpeg"
            }
        }
        var remaining = maxCharacters
        guard (1...maxMessages).contains(messages.count) else { throw unsupported }
        for message in messages {
            let content = message["content"] ?? ""
            guard content.utf8.count <= remaining * 4 else { throw unsupported }
            remaining -= content.replacingOccurrences(of: "<|", with: "< |").unicodeScalars.count
            guard remaining >= 0 else { throw unsupported }
        }
        var payload: [String: Any] = [
            "version": version, "role": request.role.rawValue,
            "id": requestId,
            "op": "generate",
            "model": model,
            "messages": messages,
            "max_tokens": request.maxOutputTokens,
            "temperature": request.temperature ?? 0.1,
            "stream": true
        ]
        if let imageB64 {
            payload["image_b64"] = imageB64
            payload["image_mime"] = imageMime ?? "image/jpeg"
        }
        var data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        guard data.count <= 24 * 1024 * 1024 else { throw unsupported }
        data.append(0x0A)
        return data
    }

    public func stream(
        _ request: BrainProviderRequest,
        apiKey: String? = nil
    ) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        HTTPTransport.makeStream { [self] continuation in
            let requestId = UUID().uuidString.lowercased()
            let model = request.modelId.isEmpty ? ProviderDefaults.localMLXDefault : request.modelId
            let frame = try Self.encodeGenerateFrame(requestId: requestId, request: request)
            let started = ContinuousClock.now
            let ttftBox = TTFTBox()
            var submitted = false
            var parser = TextToolParser(expectsTools: !request.tools.isEmpty)

            do {
                try Task.checkCancellation()
                try await transport.ensureRunning()
                try Task.checkCancellation()
                try await checkCapabilities(role: request.role, model: model)
                try Task.checkCancellation()
                submitted = true
                for try await lineData in transport.sendStream(requestJSONLine: frame, requestId: requestId) {
                    try Task.checkCancellation()
                    guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          json["id"] as? String == requestId, let type = json["type"] as? String else {
                        throw BrainService.invalidReply
                    }
                    switch type {
                    case "token":
                        if let text = json["text"] as? String, !text.isEmpty {
                            ttftBox.recordIfNeeded(since: started)
                            parser.feed(text).forEach { continuation.yield($0) }
                        }
                    case "done":
                        try parser.finish().forEach { continuation.yield($0) }
                        let inTok = (json["input_tokens"] as? Int) ?? 0
                        let outTok = (json["output_tokens"] as? Int) ?? 0
                        let elapsed = started.duration(to: .now)
                        let totalMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
                        continuation.yield(.usage(UsagePayload(
                            provider: .localMLX,
                            modelId: model,
                            inputTokens: inTok,
                            outputTokens: outTok,
                            estimatedCostUSD: 0.0,
                            ttftMs: ttftBox.value,
                            totalMs: totalMs
                        )))
                        continuation.yield(.done(finishReason: "stop"))
                        return
                    case "cancelled":
                        throw AppError(code: .cancelled, userMessage: "Local MLX generation cancelled.")
                    case "error":
                        let codeStr = (json["code"] as? String) ?? "sidecar_failed"
                        throw AppError(
                            code: codeStr == "timeout" ? .timeout : .sidecarFailed,
                            userMessage: "Local MLX failed.",
                            technicalDetail: nil,
                            retryable: codeStr == "timeout"
                        )
                    default:
                        throw BrainService.invalidReply
                    }
                }
                // An AsyncThrowingStream can end normally when its reader is cancelled.
                try Task.checkCancellation()
                throw BrainService.invalidReply
            } catch let appError as AppError {
                throw appError
            } catch is CancellationError {
                if submitted { await transport.sendCancel(targetId: requestId) }
                throw AppError(code: .cancelled, userMessage: "Local MLX generation cancelled.")
            } catch {
                throw AppError(
                    code: .sidecarFailed,
                    userMessage: "Local MLX sidecar unavailable.",
                    technicalDetail: AppError.redact(error.localizedDescription)
                )
            }
        }
    }

    public func unload() async {
        await transport.unload()
    }
}
