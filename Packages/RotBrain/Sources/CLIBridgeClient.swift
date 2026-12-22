import RotCore
import Darwin
import Foundation
import os

public enum CLIBridgeEngine: String, Codable, Sendable {
    case claude
    case codex
}

/// Hardened zero-API-key streaming bridge for locally logged-in `claude` / `codex` CLIs.
/// - Direct `Process` exec (never `/bin/sh -c`).
/// - Strict read-only sandbox flags (no shell, no computer use, no MCP, no slash commands, no web search).
/// - Minimal sanitized environment (strips unrelated API keys/tokens).
/// - Bounded duplex JSON Lines streaming. Raw stderr is discarded.
public final class CLIBridgeClient: BrainProviderClient, @unchecked Sendable {
    public let engine: CLIBridgeEngine
    public let provider: ProviderKind
    /// Measured on known targets: Claude is within about 1 pt in pixels, and 5 to 11 pt too far right on a 0-1000 grid.
    /// Codex is exact on the grid.
    public var defaultCoordFormat: CoordFormat { engine == .claude ? .xyPx : .xy1000 }
    public let executableOverride: String?
    public let searchDirectories: [String]
    private let stderrCapBytes: Int
    private let prepared = OSAllocatedUnfairLock<RunningCLI?>(uncheckedState: nil)

    public init(
        engine: CLIBridgeEngine,
        executableOverride: String? = nil,
        searchDirectories: [String]? = nil,
        stderrCapBytes: Int = 8192
    ) {
        self.engine = engine
        self.provider = engine == .claude ? .claudeCLI : .codexCLI
        self.executableOverride = executableOverride
        self.stderrCapBytes = min(65536, max(512, stderrCapBytes))
        if let searchDirectories {
            self.searchDirectories = searchDirectories
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            var dirs = [
                "\(home)/.local/bin",
                "/opt/homebrew/bin",
                "/usr/local/bin"
            ]
            if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
                dirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init))
            }
            self.searchDirectories = dirs
        }
    }

    public func resolveExecutable() -> String? {
        let fm = FileManager.default
        if let override = executableOverride, !override.isEmpty {
            return fm.isExecutableFile(atPath: override) ? override : nil
        }
        let binary = engine.rawValue
        var seen = Set<String>()
        for dir in searchDirectories where !dir.isEmpty && seen.insert(dir).inserted {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(binary).path
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public func buildInvocation(
        request: BrainProviderRequest,
        tempDirectory: URL
    ) throws -> (arguments: [String], stdinData: Data) {
        let model = request.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty && model.range(of: #"^[a-zA-Z0-9._/-]+$"#, options: .regularExpression) == nil {
            throw AppError(code: .invalidInput, userMessage: "Invalid CLI model identifier.")
        }

        let promptParts = buildPromptText(from: request)
        let lastImage = request.messages.last(where: { $0.imageData != nil })

        switch engine {
        case .claude:
            var args = [
                "-p",
                "--no-session-persistence",
                "--input-format", "stream-json",
                "--output-format", "stream-json",
                "--verbose",
                "--include-partial-messages",
                "--tools", request.enableWebSearch ? "WebSearch" : "",
                "--strict-mcp-config",
                "--setting-sources", "",
                "--disable-slash-commands"
            ]
            // Left alone, the bigger models think for a minute or more before the first word.
            // Haiku needs medium: at low it put 4 of 34 points in the wrong place, at medium none of 20, 0.2 s slower.
            let effort = switch request.thinkingLevel {
            case .none, .minimal, .low: model.contains("haiku") ? "medium" : "low"
            case .medium: "medium"
            case .high: "high"
            }
            args += ["--effort", effort]
            if request.enableWebSearch { args += ["--allowedTools", "WebSearch"] }
            let system = systemText(from: request)
            // Replaces Claude Code's own coding-agent prompt, which this has no use for.
            if !system.isEmpty { args += ["--system-prompt", system] }
            if !model.isEmpty {
                args += ["--model", model]
            }
            var content: [[String: Any]] = [["type": "text", "text": promptParts]]
            if let msg = lastImage, let data = msg.imageData {
                content.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": msg.imageMimeType ?? "image/jpeg",
                        "data": data.base64EncodedString()
                    ]
                ])
            }
            let event: [String: Any] = [
                "type": "user",
                "message": ["role": "user", "content": content]
            ]
            var encoded = try JSONSerialization.data(withJSONObject: event)
            encoded.append(0x0A)
            return (args, encoded)

        case .codex:
            var args = [
                "exec",
                "--ignore-user-config",
                "--disable", "shell_tool",
                "--disable", "computer_use",
                "--json",
                "-c", "web_search=\"\(request.enableWebSearch ? "live" : "disabled")\"",
                "-c", "model_reasoning_effort=\"low\"",
                "--skip-git-repo-check",
                "--ephemeral",
                "--sandbox", "read-only"
            ]
            if !model.isEmpty {
                args += ["--model", model]
            }
            if let msg = lastImage, let data = msg.imageData {
                let ext = (msg.imageMimeType == "image/png") ? "png" : "jpg"
                let imageURL = tempDirectory.appendingPathComponent("screen.\(ext)")
                try data.write(to: imageURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: imageURL.path)
                args += ["--image", imageURL.path]
            }
            args.append("-")
            let system = systemText(from: request)
            return (args, Data((system.isEmpty ? promptParts : "\(system)\n\n\(promptParts)").utf8))
        }
    }

    public static func sanitizedEnvironment() -> [String: String] {
        let env = ProcessInfo.processInfo.environment
        let allowKeys = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "PATH", "TERM"]
        var cleaned: [String: String] = [:]
        for key in allowKeys {
            if let value = env[key] {
                cleaned[key] = value
            }
        }
        return cleaned
    }

    private func buildPromptText(from request: BrainProviderRequest) -> String {
        if request.messages.count == 1 { return request.messages[0].text }
        return request.messages
            .map { "\($0.role.rawValue.uppercased()): \($0.text)" }
            .joined(separator: "\n\n")
    }

    private func systemText(from request: BrainProviderRequest) -> String {
        [request.systemPrompt, TextTools.instructions(for: request.tools, webSearch: request.enableWebSearch)]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    static func makeWorkFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rot-cli-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        return folder
    }

    func launch(_ executable: String, arguments: [String], in folder: URL) throws -> RunningCLI {
        let run = RunningCLI(arguments: arguments, folder: folder)
        run.process.executableURL = URL(fileURLWithPath: executable)
        run.process.environment = Self.sanitizedEnvironment()
        do {
            try run.start()
        } catch {
            run.cleanUp()
            throw AppError(
                code: .providerUnavailable,
                userMessage: "Failed to launch \(engine.rawValue.capitalized) CLI.",
                technicalDetail: AppError.redact(error.localizedDescription)
            )
        }
        return run
    }

    /// Starts the CLI ahead of a question that is probably coming, so its start-up time is over by then.
    /// It is given no question, picture or context: it only waits. Unused, it is closed after `seconds`.
    public func prepare(for request: BrainProviderRequest, keepFor seconds: Double = 45) {
        // Codex takes the picture as an argument, so it can't be started before the question exists.
        guard engine == .claude, let executable = resolveExecutable(), let folder = try? Self.makeWorkFolder() else { return }
        guard let arguments = try? buildInvocation(request: request, tempDirectory: folder).arguments,
              !prepared.withLock({ $0?.arguments == arguments && $0?.process.isRunning == true }),
              let run = try? launch(executable, arguments: arguments, in: folder) else {
            try? FileManager.default.removeItem(at: folder)
            return
        }
        let old = prepared.withLock { current in
            defer { current = run }
            return current
        }
        old?.cleanUp()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.discardPrepared(run)
        }
    }

    public func discardPrepared() { discardPrepared(nil) }

    private func discardPrepared(_ only: RunningCLI?) {
        let old = prepared.withLock { current -> RunningCLI? in
            guard only == nil || current === only else { return nil }
            defer { current = nil }
            return current
        }
        old?.cleanUp()
    }

    private func takePrepared(arguments: [String]) -> RunningCLI? {
        let ready = prepared.withLock { current in
            defer { current = nil }
            return current
        }
        guard let ready else { return nil }
        if ready.arguments == arguments, ready.process.isRunning { return ready }
        ready.cleanUp()
        return nil
    }

    public func stream(
        _ request: BrainProviderRequest,
        apiKey: String? = nil
    ) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        let started = ContinuousClock.now
        return HTTPTransport.makeStream { [self] continuation in
            try Task.checkCancellation()
            guard request.timeoutSeconds.isFinite, request.timeoutSeconds > 0 else { throw Self.expired }
            let deadline = started.advanced(by: .seconds(min(240, request.timeoutSeconds)))
            guard let executable = resolveExecutable() else {
                throw AppError(
                    code: .noProviderConfigured,
                    userMessage: "\(engine.rawValue.capitalized) CLI was not found.",
                    suggestedAction: "Install \(engine.rawValue) CLI or configure an API key in Settings → Models & Keys."
                )
            }

            let tempDir = try Self.makeWorkFolder()
            let invocation: (arguments: [String], stdinData: Data)
            do {
                invocation = try buildInvocation(request: request, tempDirectory: tempDir)
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                throw error
            }
            guard !Task.isCancelled && ContinuousClock.now < deadline else {
                try? FileManager.default.removeItem(at: tempDir)
                try Task.checkCancellation()
                throw Self.expired
            }
            let run: RunningCLI
            if let ready = takePrepared(arguments: invocation.arguments) {
                try? FileManager.default.removeItem(at: tempDir)
                run = ready
            } else {
                run = try launch(executable, arguments: invocation.arguments, in: tempDir)
            }
            defer { run.cleanUp() }
            try await readReply(run, input: invocation.stdinData, request: request,
                                started: started, deadline: deadline, continuation: continuation)
        }
    }

    static let expired = AppError(code: .timeout, userMessage: "The CLI timed out. Try again.", retryable: true)

    private func readReply(
        _ run: RunningCLI, input: Data, request: BrainProviderRequest,
        started: ContinuousClock.Instant, deadline: ContinuousClock.Instant,
        continuation: AsyncThrowingStream<BrainStreamChunk, Error>.Continuation
    ) async throws {
        let ttftBox = TTFTBox()
        var sawOutput = false
        var parser = TextToolParser(expectsTools: !request.tools.isEmpty)
        var lastMessage: String?
        var finished = false
        func checkTime() throws {
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline { throw Self.expired }
        }
        func consume(_ bytes: Data) throws {
            try checkTime()
            guard !bytes.isEmpty else { return }
            guard let line = String(data: bytes, encoding: .utf8), Self.object(in: line) != nil else {
                throw BrainService.invalidReply
            }
            if let problem = Self.problem(in: line) {
                throw Self.failure(problem, engine: engine)
            }
            for chunk in Self.parseLine(line, engine: engine, started: started, ttftBox: ttftBox, alreadySawText: sawOutput) {
                guard case .textDelta(let text) = chunk else { continuation.yield(chunk); continue }
                sawOutput = true
                // Codex emits separate messages for progress and the final answer.
                if engine == .codex { lastMessage = text }
                else { parser.feed(text).forEach { continuation.yield($0) } }
            }
            finished = Self.isFinalEvent(line)
        }

        var buffer = [UInt8](repeating: 0, count: 32768)
        var line = Data(), offset = 0, received = 0
        let writer = run.stdin.fileHandleForWriting
        var closed = false
        // All three descriptors are nonblocking. Take at most one block from
        // each per pass so even continuous stderr cannot starve input or cancellation.
        while !finished {
            try checkTime()
            var progress = false
            let exited = !run.process.isRunning
            for handle in [run.stderr.fileHandleForReading, run.stdout.fileHandleForReading] {
                let diagnostic = handle === run.stderr.fileHandleForReading
                let count = Darwin.read(handle.fileDescriptor, &buffer, diagnostic ? min(buffer.count, stderrCapBytes) : buffer.count)
                if count < 0 {
                    guard errno == EAGAIN || errno == EINTR else { throw BrainService.invalidReply }
                    continue
                }
                guard count > 0 else { continue }
                progress = true
                received += count
                guard received <= 16 * 1024 * 1024 else { throw BrainService.invalidReply }
                if diagnostic { continue }
                var part = buffer[..<count]
                while !part.isEmpty {
                    let end = part.firstIndex(of: 10) ?? part.endIndex
                    line.append(contentsOf: part[..<end])
                    guard line.count <= 1_048_576 else { throw BrainService.invalidReply }
                    if end == part.endIndex { break }
                    try consume(line)
                    line.removeAll(keepingCapacity: true)
                    if finished { break }
                    part = part[(end+1)...]
                }
            }
            if !closed && offset < input.count {
                let count = input.withUnsafeBytes {
                    Darwin.write(writer.fileDescriptor, $0.baseAddress!.advanced(by: offset), min(32768, input.count - offset))
                }
                if count > 0 { offset += count; progress = true }
                else if count < 0 && errno != EAGAIN && errno != EINTR { throw BrainService.invalidReply }
            }
            if !closed && offset == input.count {
                try writer.close()
                closed = true
            }
            if !progress && exited {
                try consume(line)
                guard run.process.terminationStatus == 0 else {
                    throw AppError(code: .providerUnavailable, userMessage: "The CLI exited with an error.",
                                   technicalDetail: "exit=\(run.process.terminationStatus)")
                }
                break
            }
            if !progress && !finished { try await Task.sleep(for: .milliseconds(3)) }
        }
        try checkTime()
        guard closed && sawOutput else { throw BrainService.invalidReply }
        if let lastMessage { parser.feed(lastMessage).forEach { continuation.yield($0) } }
        let final = try parser.finish()
        try checkTime()
        final.forEach { continuation.yield($0) }

        let elapsed = started.duration(to: .now)
        let totalMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        continuation.yield(.usage(UsagePayload(
            provider: provider,
            modelId: request.modelId.isEmpty ? "\(engine.rawValue)-cli" : request.modelId,
            inputTokens: 0,
            outputTokens: 0,
            ttftMs: ttftBox.value,
            totalMs: totalMs
        )))
        continuation.yield(.done(finishReason: "stop"))
    }

    static func object(in line: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    /// The last line of a successful answer.
    static func isFinalEvent(_ line: String) -> Bool {
        guard let json = object(in: line) else { return false }
        return switch json["type"] as? String {
        case "result": json["is_error"] as? Bool != true
        case "turn.completed": true
        default: false
        }
    }

    /// What the CLI itself says went wrong, such as a usage limit or an expired login.
    static func problem(in line: String) -> String? {
        guard let json = object(in: line), let type = json["type"] as? String else { return nil }
        switch type {
        case "result" where json["is_error"] as? Bool == true:
            return json["result"] as? String ?? "The CLI reported an error."
        case "turn.failed":
            return (json["error"] as? [String: Any])?["message"] as? String ?? "The CLI reported an error."
        default:
            return nil
        }
    }

    /// Never surfaces arbitrary provider text, including unfinished authorization headers.
    static func failure(_ problem: String, engine: CLIBridgeEngine) -> AppError {
        let name = engine == .claude ? "Claude" : "Codex"
        return isUsageLimit(problem)
            ? AppError(code: .providerRateLimited, userMessage: "Your \(name) usage limit is reached. Try again after it resets.",
                       technicalDetail: "usage limit")
            : AppError(code: .providerUnavailable, userMessage: "\(name) reported a problem. Try again.",
                       technicalDetail: "upstream error")
    }

    static func isUsageLimit(_ message: String) -> Bool {
        let text = message.lowercased()
        return ["usage limit", "session limit", "spend limit", "hit your limit", "weekly limit", "credit balance"]
            .contains { text.contains($0) }
    }

    static func parseLine(
        _ rawLine: String,
        engine: CLIBridgeEngine,
        started: ContinuousClock.Instant,
        ttftBox: TTFTBox,
        alreadySawText: Bool
    ) -> [BrainStreamChunk] {
        switch engine {
        case .codex:
            guard let json = object(in: rawLine), json["type"] as? String == "item.completed",
                  let item = json["item"] as? [String: Any], item["type"] as? String == "agent_message",
                  let text = item["text"] as? String, !text.isEmpty else { return [] }
            ttftBox.recordIfNeeded(since: started)
            return [.textDelta(text)]

        case .claude:
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return []
            }
            let type = (json["type"] as? String) ?? ""
            switch type {
            case "stream_event":
                if let event = json["event"] as? [String: Any],
                   let delta = event["delta"] as? [String: Any],
                   (delta["type"] as? String) == "text_delta",
                   let text = delta["text"] as? String, !text.isEmpty {
                    ttftBox.recordIfNeeded(since: started)
                    return [.textDelta(text)]
                }
            case "assistant":
                // The CLI writes its own errors, such as a usage limit, as if the model had said them.
                // The result line that follows reports them properly.
                if !alreadySawText, json["error"] == nil,
                   let message = json["message"] as? [String: Any], message["model"] as? String != "<synthetic>",
                   let content = message["content"] as? [[String: Any]] {
                    var out: [BrainStreamChunk] = []
                    for block in content where (block["type"] as? String) == "text" {
                        if let text = block["text"] as? String, !text.isEmpty {
                            ttftBox.recordIfNeeded(since: started)
                            out.append(.textDelta(text))
                        }
                    }
                    return out
                }
            case "result":
                if (json["is_error"] as? Bool) == true {
                    return []
                }
                if !alreadySawText, let resultText = json["result"] as? String, !resultText.isEmpty {
                    ttftBox.recordIfNeeded(since: started)
                    return [.textDelta(resultText)]
                }
            default:
                break
            }
            return []
        }
    }

}

/// Only signal a group that this child demonstrably led immediately after launch.
final class RunningCLI: @unchecked Sendable {
    let arguments: [String]
    let process = Process()
    let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let folder: URL
    private var group: pid_t?

    init(arguments: [String], folder: URL) {
        self.arguments = arguments
        self.folder = folder
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
    }

    func start() throws {
        let writer = stdin.fileHandleForWriting.fileDescriptor
        guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0 else { throw BrainService.invalidReply }
        for fd in [writer, stdout.fileHandleForReading.fileDescriptor, stderr.fileHandleForReading.fileDescriptor] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw BrainService.invalidReply }
        }
        try process.run()
        let pid = process.processIdentifier
        if pid > 1, getpgid(pid) == pid, getpgrp() != pid { group = pid }
    }

    func cleanUp() {
        try? stdin.fileHandleForWriting.close()
        try? stdout.fileHandleForReading.close()
        try? stderr.fileHandleForReading.close()
        let pid = process.processIdentifier
        if let group, group == pid, group != getpgrp() {
            _ = kill(-group, SIGKILL)
        } else if pid > 1 && process.isRunning {
            _ = kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: folder)
    }
}
