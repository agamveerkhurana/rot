import RotCore
import Foundation
import Testing
@testable import RotBrain

@Suite("CLIBridgeClient Hardening & Streaming")
struct CLIBridgeClientTests {
    @Test func claudeAndCodexArgumentsAreHardenedReadOnly() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rot-cli-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let req = BrainProviderRequest(
            turnId: TurnID(rawValue: "t-cli-args"),
            modelId: "test-model",
            systemPrompt: "Sys",
            messages: [BrainMessage(role: .user, text: "Hello")]
        )

        let claude = CLIBridgeClient(engine: .claude)
        let claudeInv = try claude.buildInvocation(request: req, tempDirectory: tmp)
        #expect(claudeInv.arguments.contains("--tools"))
        #expect(claudeInv.arguments.contains("--strict-mcp-config"))
        #expect(claudeInv.arguments.contains("--setting-sources"))
        #expect(claudeInv.arguments.contains("--disable-slash-commands"))
        #expect(claudeInv.arguments.contains("stream-json"))
        #expect(claudeInv.arguments.contains("--no-session-persistence"))

        let codex = CLIBridgeClient(engine: .codex)
        let codexInv = try codex.buildInvocation(request: req, tempDirectory: tmp)
        #expect(codexInv.arguments.contains("read-only"))
        #expect(codexInv.arguments.contains("shell_tool"))
        #expect(codexInv.arguments.contains("computer_use"))
        #expect(codexInv.arguments.contains(#"web_search="disabled""#))
        #expect(codexInv.arguments.contains("--ephemeral"))
        #expect(codexInv.arguments.last == "-")

        let env = CLIBridgeClient.sanitizedEnvironment()
        #expect(env["OPENAI_API_KEY"] == nil)
        #expect(env["ANTHROPIC_API_KEY"] == nil)
        #expect(env["GEMINI_API_KEY"] == nil)
    }

    @Test func stubClaudeStreamsProgressivelyAndCancelsUnder250ms() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rot-stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stubStream = dir.appendingPathComponent("claude-stream")
        let streamScript = """
        #!/bin/sh
        cat >/dev/null
        echo '{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"Hel"}}}'
        echo '{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"lo!"}}}'
        echo '{"type":"result","is_error":false,"result":"Hello!"}'
        """
        try streamScript.write(to: stubStream, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubStream.path)

        let client = CLIBridgeClient(engine: .claude, executableOverride: stubStream.path)
        let req = BrainProviderRequest(turnId: .new(), modelId: "", systemPrompt: "", messages: [BrainMessage(role: .user, text: "Hi")])
        var deltas: [String] = []
        for try await chunk in client.stream(req) {
            if case .textDelta(let t) = chunk { deltas.append(t) }
        }
        #expect(deltas.joined() == "Hello!")

        // Hanging stub killed cleanly on cancel in <250ms!
        let stubHang = dir.appendingPathComponent("claude-hang")
        let pidFile = dir.appendingPathComponent("child.pid")
        let hangScript = """
        #!/bin/sh
        cat >/dev/null
        echo $$ > "\(pidFile.path)"
        echo '{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"start"}}}'
        echo '{"type":"heartbeat"}'
        exec sleep 5
        """
        try hangScript.write(to: stubHang, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubHang.path)

        let hangClient = CLIBridgeClient(engine: .claude, executableOverride: stubHang.path)
        let started = AsyncStream<String>.makeStream()
        let task = Task {
            defer { started.continuation.finish() }
            for try await chunk in hangClient.stream(req) {
                if case .textDelta(let text) = chunk { started.continuation.yield(text) }
            }
        }
        defer { task.cancel() }
        let first = await started.stream.first { _ in true }
        try #require(first == "start")
        let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try #require(pid > 0 && kill(pid, 0) == 0)
        let start = ContinuousClock.now
        task.cancel()
        _ = try? await task.value
        while kill(pid, 0) == 0 && start.duration(to: .now) < .milliseconds(250) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        #expect(ms < 250.0)

        // Non-zero exit captures bounded redacted stderr!
        let stubErr = dir.appendingPathComponent("claude-err")
        let errScript = """
        #!/bin/sh
        cat >/dev/null
        echo "auth failed Bearer sk-secret-cli-leak-123456" >&2
        exit 2
        """
        try errScript.write(to: stubErr, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubErr.path)
        let errClient = CLIBridgeClient(engine: .claude, executableOverride: stubErr.path)
        do {
            for try await _ in errClient.stream(req) {}
            Issue.record("Expected error from non-zero stub")
        } catch let error as AppError {
            #expect(error.code == .providerUnavailable)
            #expect(error.technicalDetail?.contains("exit=2") == true)
            #expect(!(error.technicalDetail?.contains("sk-secret-cli-leak-123456") ?? true))
        }
    }
}
