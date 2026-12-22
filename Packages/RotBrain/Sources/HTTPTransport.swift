import RotCore
import Foundation

/// Shared zero-cookie, pooled HTTP/2 transport for streaming SSE provider calls.
public enum HTTPTransport {
    public static func makeDefaultSession(timeoutSeconds: TimeInterval = 60) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = max(timeoutSeconds, 240)
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }

    public static func validateEndpointURL(_ raw: String, allowLoopbackHTTP: Bool = false) throws -> URL {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            throw AppError(
                code: .invalidInput,
                userMessage: "Invalid provider endpoint URL.",
                technicalDetail: "endpoint malformed"
            )
        }
        if scheme == "https" {
            return url
        }
        if allowLoopbackHTTP && scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1") {
            return url
        }
        throw AppError(
            code: .securityViolation,
            userMessage: "Provider endpoint must use HTTPS.",
            technicalDetail: "rejected scheme=\(scheme)"
        )
    }

    public static func mapHTTPStatus(_ status: Int, bodySnippet: String, providerLabel: String) -> AppError {
        // An arbitrary response may contain credentials split across lines or truncated in a header.
        let diagnostic = "HTTP \(status)"
        switch status {
        case 401, 403:
            return AppError(
                code: .providerAuthFailed,
                userMessage: "\(providerLabel) rejected the API key or access permissions.",
                technicalDetail: diagnostic,
                retryable: false,
                suggestedAction: "Check your API key in Settings → Models & Keys."
            )
        case 429:
            return AppError(
                code: .providerRateLimited,
                userMessage: "\(providerLabel) rate limit reached. Try again later.",
                technicalDetail: diagnostic,
                retryable: true,
                suggestedAction: "Wait a moment or check provider quota."
            )
        case 408, 504:
            return AppError(
                code: .timeout,
                userMessage: "\(providerLabel) timed out.",
                technicalDetail: diagnostic,
                retryable: true
            )
        case 500...599:
            return AppError(
                code: .providerUnavailable,
                userMessage: "\(providerLabel) is temporarily unavailable.",
                technicalDetail: diagnostic,
                retryable: true
            )
        default:
            return AppError(
                code: .providerUnavailable,
                userMessage: "\(providerLabel) returned an error (HTTP \(status)).",
                technicalDetail: diagnostic,
                retryable: false
            )
        }
    }

    public static func mapTransportError(_ error: Error, providerLabel: String) -> AppError {
        if let appError = error as? AppError {
            return appError
        }
        if error is CancellationError {
            return AppError(code: .cancelled, userMessage: "Request cancelled.")
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return AppError(code: .cancelled, userMessage: "Request cancelled.")
            case .timedOut:
                return AppError(
                    code: .timeout,
                    userMessage: "\(providerLabel) timed out before responding.",
                    technicalDetail: "URL error \(urlError.errorCode)",
                    retryable: true
                )
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return AppError(
                    code: .providerUnavailable,
                    userMessage: "Could not reach \(providerLabel). Check your connection.",
                    technicalDetail: "URL error \(urlError.errorCode)",
                    retryable: true
                )
            default:
                return AppError(
                    code: .providerUnavailable,
                    userMessage: "\(providerLabel) network error.",
                    technicalDetail: "URL error \(urlError.errorCode)",
                    retryable: false
                )
            }
        }
        return AppError(
            code: .providerUnavailable,
            userMessage: "\(providerLabel) request failed.",
            technicalDetail: "Transport error",
            retryable: false
        )
    }

    /// Streams parsed SSE events directly from `URLSession.bytes(for:)`.
    /// Cancelling the parent `Task` tears down the byte stream promptly (<50ms).
    public static func streamSSE(
        request: URLRequest,
        session: URLSession,
        providerLabel: String,
        onEvent: @Sendable (SSEEvent) throws -> Void
    ) async throws {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppError(code: .providerUnavailable, userMessage: "\(providerLabel) returned a non-HTTP response.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPStatus(http.statusCode, bodySnippet: "", providerLabel: providerLabel)
        }

        // NOTE: Do NOT use `bytes.lines` — Swift Foundation's AsyncLineSequence skips empty lines,
        // which breaks SSE's blank-line (`\n\n`) event framing! Split raw UTF-8 bytes on 0x0A instead.
        var parser = SSEParser()
        let invalid = AppError(code: .providerUnavailable, userMessage: "The provider sent an invalid or oversized event.")
        var totalBytes = 0, eventBytes = 0
        var lineBuffer: [UInt8] = []
        lineBuffer.reserveCapacity(256)
        for try await byte in bytes {
            try Task.checkCancellation()
            totalBytes += 1
            eventBytes += 1
            guard eventBytes <= 1_048_576, totalBytes <= 16_777_216 else { throw invalid }
            if byte == 0x0A {
                guard let line = String(bytes: lineBuffer, encoding: .utf8) else { throw invalid }
                if line.isEmpty || line == "\r" { eventBytes = 0 }
                lineBuffer.removeAll(keepingCapacity: true)
                if let event = parser.feed(line: line) {
                    try onEvent(event)
                }
            } else {
                lineBuffer.append(byte)
            }
        }
        if !lineBuffer.isEmpty {
            guard let line = String(bytes: lineBuffer, encoding: .utf8) else { throw invalid }
            if let event = parser.feed(line: line) {
                try onEvent(event)
            }
        }
        if let trailing = parser.flush() {
            try onEvent(trailing)
        }
    }

    static func eventObject(_ text: String, event: String?, provider: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw AppError(code: .providerUnavailable, userMessage: "The provider returned an incomplete event.")
        }
        if object["error"] is [String: Any] || event == "error" || object["type"] as? String == "error" {
            let error = object["error"] as? [String: Any]
            let code = error?["code"] as? Int ?? (error?["type"] as? String == "rate_limit_error" ? 429 : 500)
            throw mapHTTPStatus(code, bodySnippet: "", providerLabel: provider)
        }
        return object
    }

    /// Helper to wrap an async producer into a cancellable `AsyncThrowingStream` whose `onTermination`
    /// cancels the underlying streaming task immediately.
    public static func makeStream(
        operation: @escaping @Sendable (AsyncThrowingStream<BrainStreamChunk, Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await operation(continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: AppError(code: .cancelled, userMessage: "Request cancelled."))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

/// Stream progress immediately. Only release executable calls after a clean
/// protocol finish, so an error or EOF after a valid-looking object wins.
final class PendingProviderTools: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [ToolCallDraft] = []
    func hold(_ chunk: BrainStreamChunk) throws -> Bool {
        guard case .toolCall(let draft) = chunk else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard calls.count < 32, draft.argumentsJSON.utf8.count <= 2_097_152 else { throw BrainService.invalidReply }
        calls.append(draft)
        return true
    }

    func finish(_ reason: String?, allowed: Set<String>) throws -> [BrainStreamChunk] {
        lock.lock()
        defer { lock.unlock() }
        guard let reason, allowed.contains(reason) else { throw BrainService.invalidReply }
        return calls.map(BrainStreamChunk.toolCall)
    }
}
