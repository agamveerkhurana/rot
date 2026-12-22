import RotCore
import RotPlatform
import Foundation
import Testing
@testable import RotBrain

/// The two logged-in assistants, played by small scripts.
@Suite("Claude and Codex logins", .serialized)
struct CLIFallbackTests {
    /// What Claude really prints at a limit: its own words dressed as the model's, then an error result.
    private static let limited = #"""
    echo '{"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":"You have hit your session limit"}]},"error":"rate_limit"}'
    echo '{"type":"result","is_error":true,"result":"You have hit your session limit"}'
    """#
    private static let codexAnswer = #"echo '{"type":"item.completed","item":{"type":"agent_message","text":"From Codex"}}'; echo '{"type":"turn.completed"}'"#

    private final class Box: @unchecked Sendable { var route: TurnRoute? }

    private struct Setup {
        let root: URL, bus = EventBus(), box = Box(), brain: BrainService
        init(claude: String, codex: String, revision: @escaping @Sendable (CLIBridgeClient) -> String? = { _ in "account" }) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("rot-login-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            func client(_ engine: CLIBridgeEngine, _ body: String) throws -> CLIBridgeClient {
                let file = root.appendingPathComponent(engine.rawValue)
                let script = "#!/bin/sh\n{ printf '%s' \"$*\" | tr '\\n' ' '; echo; } >> '\(root.path)/\(engine.rawValue).log'\ncat >/dev/null\n\(body)\n"
                try Data(script.utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
                return CLIBridgeClient(engine: engine, executableOverride: file.path)
            }
            self.root = root
            let box = box
            brain = BrainService(
                eventBus: bus, secretStore: InMemorySecretStore(),
                configurations: ProviderDefaults.defaultConfigurations().filter { BrainService.isCLI($0.provider) }.map {
                    ProviderConfig(id: $0.id, provider: $0.provider, modelId: "", priority: $0.priority)
                },
                clients: [.claudeCLI: try client(.claude, claude), .codexCLI: try client(.codex, codex)],
                consentHandler: { _, present in await present(); return .allowOnce },
                onRoute: { box.route = $0; return true }, cliAccountRevision: revision
            )
        }
        func calls(_ name: String) -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent("\(name).log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func ask(_ privacy: PrivacyMode) async throws -> (text: String?, error: AppError?, cards: Int) {
            let stream = await bus.subscribe()
            _ = try await brain.submitTurn(.init(sessionId: UUID().uuidString, prompt: "Hi", screenContext: .off, privacyMode: privacy))
            var cards = 0
            for await item in stream {
                switch item.event {
                case .consentRequest: cards += 1
                case .turnEnd(let end): return (end.finalText, nil, cards)
                case .turnError(let error): return (nil, error, cards)
                default: break
                }
            }
            return (nil, nil, cards)
        }
    }

    @Test(.timeLimit(.minutes(1))) func codexTakesOverAtClaudesLimitWithoutAsking() async throws {
        let s = try Setup(claude: Self.limited, codex: Self.codexAnswer)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let first = try await s.ask(.cloudFast)
        #expect(first.text == "From Codex" && first.cards == 0)
        // The next question does not wait for the same refusal.
        #expect(try await s.ask(.cloudFast).text == "From Codex")
        #expect(s.calls("claude").count == 1 && s.calls("codex").count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aFollowUpUsesTheModelForTheJobAndAlsoFallsBack() async throws {
        let answer = #"echo '{"type":"result","is_error":false,"result":"From Claude"}'"#
        let once = "if [ $(wc -l < \"$(dirname \"$0\")/claude.log\") -eq 1 ]; then \(answer); else \(Self.limited)\nfi"
        let s = try Setup(claude: once, codex: Self.codexAnswer)
        defer { try? FileManager.default.removeItem(at: s.root) }
        #expect(try await s.ask(.cloudFast).text == "From Claude")
        let route = try #require(s.box.route)
        let followUp = try await s.brain.complete(role: .research, privacyMode: .cloudFast, route: route, systemPrompt: "", text: "Rig", tools: { _ in [] })
        #expect(followUp.text == "From Codex" && followUp.provider == .codexCLI)
        #expect(s.calls("claude").last?.contains("--effort low") == true)
        #expect(s.calls("claude").last?.contains("claude-sonnet-5-5") == true)
        #expect(s.calls("codex").last?.contains("gpt-6.1-terra") == true)
    }

    @Test(.timeLimit(.minutes(1))) func anApprovedDestinationIsNeverSwapped() async throws {
        let s = try Setup(claude: Self.limited, codex: Self.codexAnswer)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let result = try await s.ask(.perTurnConfirm)
        #expect(result.cards == 1 && result.error?.code == .providerRateLimited)
        #expect(s.calls("codex").isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aLoggedOutClaudeIsSkipped() async throws {
        let s = try Setup(claude: Self.limited, codex: Self.codexAnswer) { $0.engine == .codex ? "account" : nil }
        defer { try? FileManager.default.removeItem(at: s.root) }
        #expect(try await s.ask(.cloudFast).text == "From Codex")
        #expect(s.calls("claude").isEmpty)
    }

    @Test func accountTagChangesWithTheAccountAndHidesIt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rot-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func tag(_ engine: CLIBridgeEngine, _ json: String) throws -> String? {
            try Data(json.utf8).write(to: home.appendingPathComponent(engine == .claude ? ".claude.json" : ".codex/auth.json"))
            return CLIAccount.revision(engine: engine, home: home)
        }
        #expect(CLIAccount.revision(engine: .claude, home: home) == nil)
        let one = try tag(.claude, #"{"oauthAccount":{"accountUuid":"person-one"}}"#)
        #expect(one != nil && one?.contains("person-one") == false)
        #expect(try tag(.claude, #"{"oauthAccount":{"accountUuid":"person-two"}}"#) != one)
        #expect(try tag(.claude, #"{"numStartups":3}"#) == nil)
        #expect(try tag(.codex, #"{"tokens":{"account_id":"a"}}"#) != nil)
        #expect(try tag(.codex, #"{"tokens":{}}"#) == nil)
    }

    @Test func elementBoxesUseTheUnitsOfTheAnswer() throws {
        let item = GroundCandidate(label: "Save", point: .init(x: 0.55, y: 0.25)!, rect: .clamped(x: 0.5, y: 0.2, width: 0.1, height: 0.1), confidence: 1, source: "accessibility")
        let size = PixelSize(width: 1500, height: 900)
        #expect(BrainService.elementList([item], format: .xyPx, imageSize: size)?.contains("Save @ [750,180,900,270]") == true)
        #expect(BrainService.elementList([item], format: .xy1000, imageSize: size)?.contains("Save @ [500,200,600,300]") == true)
        #expect(BrainService.elementList([item], format: .yx1000, imageSize: size)?.contains("Save @ [200,500,300,600]") == true)
        #expect(BrainService.elementList([], format: .xyPx, imageSize: size) == nil)
    }
}
