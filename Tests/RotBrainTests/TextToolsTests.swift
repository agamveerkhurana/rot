import RotCore
import Foundation
import Testing
@testable import RotBrain

@Suite("Text tools")
struct TextToolsTests {
    /// Feeds one character at a time, the worst case for a split marker.
    private func run(_ text: String, expectsTools: Bool = true) throws -> (text: String, calls: [ToolCallDraft]) {
        var parser = TextToolParser(expectsTools: expectsTools)
        var chunks: [BrainStreamChunk] = []
        for character in text { chunks += parser.feed(String(character)) }
        chunks += try parser.finish()
        return (
            chunks.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined(),
            chunks.compactMap { if case .toolCall(let c) = $0 { c } else { nil } }
        )
    }

    @Test func plainWordsPassThrough() throws {
        let words = "Use f(x) = {x | x > 0}. Press `Return` to finish."
        #expect(try run(words).text == words)
        #expect(try run("{\"a\":1}", expectsTools: false).text == "{\"a\":1}")
    }

    @Test(arguments: ["", "```json\n"]) func toolJSONBecomesCalls(prefix: String) throws {
        let reply = prefix + #"{"tools":[{"name":"remember","arguments":{"text":"if (a) { b(\"}\"); }"}},{"name":"x","arguments":{}}]}"# + (prefix.isEmpty ? "" : "\n```")
        let result = try run(reply)
        #expect(result.text.isEmpty)
        #expect(result.calls.map(\.name) == ["remember", "x"])
        #expect(result.calls[0].parsedArguments.objectValue?["text"]?.stringValue == #"if (a) { b("}"); }"#)
    }

    @Test func wordsBeforeACallAreKeptAndTheJSONIsNotSpoken() throws {
        let result = try run(#"Here it is. {"tools":[{"name":"point_on_screen","arguments":{}}]}"#)
        #expect(result.text == "Here it is. ")
        #expect(result.calls.count == 1)
    }

    /// Both are real replies from the on-device model.
    @Test(arguments: [
        #"{"tools": [{"name": "web_research", "arguments": {"targets": [{"coord": [815, 115], "label": "a } b"}]}]}"#,
        #"{"tools":[{"name":"web_research","arguments":{"targets":[{"coord":[815,115]}]}}]"#
    ]) func droppedBraceCannotAuthorizeATool(reply: String) {
        #expect(throws: AppError.self) { try run(reply) }
    }

    @Test func aCutOffCallIsAnErrorNotSpeech() {
        #expect(throws: AppError.self) { try run(#"{"tools":[{"name":"web_res"#) }
    }

    @Test func spokenWordsArriveBeforeTheRestOfTheCall() throws {
        let reply = #"{"tools":[{"name":"web_research","arguments":{"spoken_intro":"I\u2019ll \"build\" it \ud83d\ude00.","query":"Rig","summary":"long"}}]}"#
        var parser = TextToolParser(expectsTools: true)
        var said = "", saidBeforeTitle = ""
        for character in reply {
            for case .textDelta(let words) in parser.feed(String(character)) { said += words }
            if character == "T" || character == "R" { saidBeforeTitle = said }
        }
        #expect(said == "I\u{2019}ll \"build\" it \u{1F600}.")
        #expect(saidBeforeTitle == said)
        #expect(try parser.finish().count == 1)
        // The same words inside one whole message, as Codex sends it.
        #expect(try run(reply).text == said)
    }

    @Test func theClaudeCLIIsToldNotToThinkForLong() throws {
        func arguments(_ level: ThinkingLevel, _ model: String) throws -> [String] {
            let request = BrainProviderRequest(
                turnId: .new(), modelId: model, systemPrompt: "s", messages: [BrainMessage(role: .user, text: "q")], thinkingLevel: level
            )
            return try CLIBridgeClient(engine: .claude).buildInvocation(request: request, tempDirectory: FileManager.default.temporaryDirectory).arguments
        }
        for (level, model, effort) in [
            (ThinkingLevel.minimal, ProviderDefaults.anthropicFast, "medium"), (.low, ProviderDefaults.anthropicSmart, "low"), (.high, "", "high")
        ] {
            let sent = try arguments(level, model)
            let flag = try #require(sent.firstIndex(of: "--effort"))
            #expect(sent[flag + 1] == effort)
        }
    }
}

extension TextToolsTests {
    @Test func regularJSONObjectWithNameIsAnAnswer() throws {
        for text in [#"{"name":"A sample","version":1}"#, #"{"name":"web_research","arguments":{"query":"example"}}"#] {
            let result = try run(text)
            #expect(result.calls.isEmpty)
            #expect(result.text == text)
        }
    }

    @Test func partialOrMixedToolEnvelopeIsNeverExecutable() {
        for invalid in [#"{"tools":[{"name":"first","arguments":{}},42]}"#,
                        #"{"tools":[{"name":"first","arguments":"str"}]}"#,
                        #"{"tools":[{"name":"first","arguments":{}}]} trailing"#] {
            #expect(throws: AppError.self) { try run(invalid) }
        }
    }
}

extension TextToolsTests {
    @Test func slipsInAPointingReplyAreRepaired() throws {
        let good = ##"{"tools":[{"name":"point_on_screen","arguments":{"spoken_answer":"Top right.","targets":[{"label":"Save","coord":[812,96]}]}}]}"##
        let slips = [
            String(good.dropLast(2)), String(good.dropLast()), good + "}", good + " Done.",
            good.replacingOccurrences(of: "[812,96]}]}}", with: "[812,96]}}}"),
            good.replacingOccurrences(of: "Top right.", with: "Top\nright.")
        ]
        for reply in slips {
            let call = try #require(try run(reply).calls.first, "\(reply)")
            let target = call.parsedArguments.objectValue?["targets"]?.arrayValue?.first?.objectValue
            #expect(target?["coord"]?.arrayValue?.compactMap(\.doubleValue) == [812, 96])
        }
    }

    @Test func aCutOffPositionIsNeverGuessedButTheSpokenAnswerStays() throws {
        let cut = ##"{"tools":[{"name":"point_on_screen","arguments":{"spoken_answer":"Top right.","targets":[{"label":"Save","coord":[812,9"##
        let result = try run(cut)
        #expect(result.calls.isEmpty)
        #expect(result.text == "Top right.")
        #expect(throws: AppError.self) {
            try run(##"{"tools":[{"name":"drive_desktop","arguments":{"spoken_intro":"I'll do it.","goal":"Ri"##)
        }
        #expect(throws: AppError.self) {
            try run(##"{"tools":[{"name":"web_research","arguments":{"query":"x"}}]"##)
        }
    }
}
