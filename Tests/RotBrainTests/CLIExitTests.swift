import RotCore
import Darwin
import Foundation
import Testing
@testable import RotBrain

/// One at a time: these measure time, and one of them starts 120 processes.
@Suite("CLI exit", .serialized)
struct CLIExitTests {
    private func fakeCLI(_ body: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rot-cli-\(UUID().uuidString).sh")
        try "#!/bin/bash\ncat >/dev/null\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    private func answer(_ path: String) async throws -> String {
        defer { try? FileManager.default.removeItem(atPath: path) }
        var text = ""
        let request = BrainProviderRequest(turnId: .new(), modelId: "", systemPrompt: "", messages: [BrainMessage(role: .user, text: "x")])
        for try await chunk in CLIBridgeClient(engine: .codex, executableOverride: path).stream(request) {
            if case .textDelta(let delta) = chunk { text += delta }
        }
        return text
    }

    private static let reply = #"echo '{"type":"item.completed","item":{"type":"agent_message","text":"Checking…"}}'; echo '{"type":"item.completed","item":{"type":"agent_message","text":"Done"}}'"#

    /// About one in four real answers used to hang here, so once proves nothing.
    @Test(.timeLimit(.minutes(1))) func everyFinishedCLIIsNoticed() async throws {
        for _ in 0..<15 {
            try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<8 { group.addTask { try await answer(fakeCLI(Self.reply)) } }
                for try await text in group { #expect(text == "Done") }
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aHelperLeftRunningDoesNotHoldUpTheAnswer() async throws {
        let started = ContinuousClock.now
        #expect(try await answer(fakeCLI("\(Self.reply); sleep 8 1>/dev/null &")) == "Done")
        #expect(started.duration(to: .now) < .seconds(4))
    }

    @Test func theCLIsOwnProblemIsReported() async throws {
        let path = try fakeCLI(#"echo '{"type":"turn.failed","error":{"message":"usage limit reached"}}'; exit 1"#)
        await #expect { try await answer(path) } throws: { ($0 as? AppError)?.technicalDetail?.contains("usage limit") == true }
    }

    private func request(_ system: String) -> BrainProviderRequest {
        BrainProviderRequest(turnId: .new(), modelId: "", systemPrompt: system, messages: [BrainMessage(role: .user, text: "x")])
    }

    private func text(_ client: CLIBridgeClient, _ request: BrainProviderRequest) async throws -> String {
        var text = ""
        for try await chunk in client.stream(request) { if case .textDelta(let delta) = chunk { text += delta } }
        return text
    }

    /// The fake writes its process number when it starts, takes a while to start, and is slow to shut down.
    private func slowClaude() throws -> (path: String, starts: URL) {
        let starts = FileManager.default.temporaryDirectory.appendingPathComponent("rot-starts-\(UUID().uuidString)")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rot-claude-\(UUID().uuidString).sh")
        try """
        #!/bin/bash
        echo $$ >> '\(starts.path)'
        sleep 1
        cat >/dev/null
        echo '{"type":"result","is_error":false,"result":"Done"}'
        sleep 6
        """.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return (url.path, starts)
    }

    private func started(_ url: URL) -> [pid_t] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }

    /// macOS checks a new program before its first run, so starting one can take a second.
    private func waitForStarts(_ count: Int, _ url: URL) async -> Bool {
        for _ in 0..<300 {
            if started(url).count == count { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func allGone(_ pids: [pid_t]) async -> Bool {
        for _ in 0..<100 {
            if pids.allSatisfy({ kill($0, 0) != 0 }) { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    @Test(.timeLimit(.minutes(1))) func aPreparedCLIAnswersAndNothingWaitsForItToShutDown() async throws {
        let fake = try slowClaude()
        let client = CLIBridgeClient(engine: .claude, executableOverride: fake.path)
        client.prepare(for: request("a"))
        client.prepare(for: request("a"))
        #expect(await waitForStarts(1, fake.starts))
        let asked = ContinuousClock.now
        #expect(try await text(client, request("a")) == "Done")
        #expect(asked.duration(to: .now) < .seconds(4))
        #expect(started(fake.starts).count == 1)
        #expect(await allGone(started(fake.starts)))
    }

    @Test(.timeLimit(.minutes(1))) func aCLIPreparedForSomethingElseIsThrownAway() async throws {
        let fake = try slowClaude()
        let client = CLIBridgeClient(engine: .claude, executableOverride: fake.path)
        client.prepare(for: request("a"))
        #expect(await waitForStarts(1, fake.starts))
        #expect(try await text(client, request("b")) == "Done")
        client.prepare(for: request("a"), keepFor: 2)
        #expect(await waitForStarts(3, fake.starts))
        #expect(await allGone(started(fake.starts)))
    }
}

extension CLIExitTests {
    @Test(arguments: ["silent", "blocked", "duplex", "descendant", "early", "late", "oversized"])
    func boundedPipes(_ mode: String) async throws {
        let path = try fakeCLI("")
        let record = URL(fileURLWithPath: path + ".pids")
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(at: record)
        }
        let delay = "sleep 3 & echo $! >> '\(record.path)'"
        let script = switch mode {
        case "silent": "cat >/dev/null; \(delay); wait"
        case "blocked": "\(delay); wait"
        case "duplex": #"for i in {1..5000}; do echo '{"type":"progress"}'; echo 'progress on stderr' >&2; done; cat >/dev/null; "# + Self.reply
        case "descendant": "cat >/dev/null; \(delay); \(Self.reply)"
        case "early": "exit 1"
        case "late": "cat >/dev/null; sleep 1.5; \(Self.reply)"
        default: "cat >/dev/null; /usr/bin/head -c 1100000 /dev/zero"
        }
        try "#!/bin/bash\nif [[ $# -eq 0 ]]; then exit 0; fi\necho $$ > '\(record.path)'\n\(script)\n".write(toFile: path, atomically: false, encoding: .utf8)
        // Exclude macOS first-run verification of the newly generated file.
        // The measured request still launches its own process under the deadline.
        let warm = Process()
        warm.executableURL = URL(fileURLWithPath: path)
        try warm.run()
        for _ in 0..<500 where warm.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!warm.isRunning)
        let client = CLIBridgeClient(engine: .codex, executableOverride: path)
        let size = ["blocked", "duplex", "early"].contains(mode) ? 2 * 1024 * 1024 : 8
        let request = BrainProviderRequest(turnId: .new(), modelId: "", systemPrompt: "",
            messages: [BrainMessage(role: .user, text: String(repeating: "x", count: size))], timeoutSeconds: 1)
        let start = ContinuousClock.now
        var answer = "", failure: AppError?
        do { answer = try await text(client, request) }
        catch { failure = error as? AppError }
        #expect(start.duration(to: .now) < .milliseconds(1250))
        if mode == "duplex" || mode == "descendant" {
            #expect(answer == "Done" && failure == nil)
        } else if mode == "early" || mode == "oversized" {
            #expect(failure?.code == .providerUnavailable)
        } else {
            #expect(answer.isEmpty && failure?.code == .timeout)
        }
        let children = started(record)
        #expect(!children.isEmpty)
        #expect(await allGone(children))
        #expect(start.duration(to: .now) < .milliseconds(1250))
    }
}
