import Foundation
import RotCore
import Testing
@testable import RotBrain

/// Asks the real service. ROT_LIVE=codex, or ROT_LIVE=gemini with the key in GEMINI_API_KEY.
@Suite("Real service", .serialized, .enabled(if: ["codex", "gemini"].contains(ProcessInfo.processInfo.environment["ROT_LIVE"] ?? "")))
struct RelayLiveTests {
    private let environment = ProcessInfo.processInfo.environment
    private var isCodex: Bool { environment["ROT_LIVE"] == "codex" }
    private var key: String? { environment["GEMINI_API_KEY"] }

    @Test func answersAndMarksTheRightPlace() async throws {
        let model: any LiveModelStreaming = isCodex ? RelayLineSession<LiveDialect>.codex() : GeminiLiveSession(key: { [key] in key })
        let began = ContinuousClock.now
        var first: Duration?, all: [LiveCommand] = [], sound = 0
        let text = "User: Say hello in one short sentence, then point at the Save button.\n\nControls as ref role \"name\" [x1,y1,x2,y2]:\ne1 Button \"Save\" [780,180,820,220]"
        for try await command in await model.send(.init(text: text)) {
            first = first ?? began.duration(to: .now)
            if case .speech(let speech) = command { sound += speech.audio.count }
            all.append(command)
        }
        await model.end()
        print("REAL first=\(first.map { "\($0)" } ?? "-") total=\(began.duration(to: .now)) sound=\(sound) \(all.filter { if case .speech = $0 { false } else { true } })")
        #expect(all.contains { if case .say = $0 { true } else if case .speech = $0 { true } else { false } })
        #expect(all.contains {
            guard case .mark(_, let at, let rect, _, _, _) = $0 else { return false }
            let place = at ?? rect.map { [($0[0] + $0[2]) / 2, ($0[1] + $0[3]) / 2] } ?? []
            return place.count == 2 && abs(place[0] - 800) < 40 && abs(place[1] - 200) < 40
        })
    }

    @Test func buildsAnObject() async throws {
        let builder = isCodex ? RelayModelBuilder.codex() : RelayModelBuilder.gemini(model: ProviderDefaults.geminiDefault, key: { [key] in key })
        let began = ContinuousClock.now
        var parts = 0, problems: [String] = []
        for try await command in await builder.build("a coffee cup", jpeg: nil) {
            if case .part = command { parts += 1 }
            if case .problem(let text) = command { problems.append(text) }
        }
        await builder.end()
        print("REAL parts=\(parts) total=\(began.duration(to: .now)) \(problems)")
        #expect(parts >= 2 && problems.isEmpty)
    }
}
