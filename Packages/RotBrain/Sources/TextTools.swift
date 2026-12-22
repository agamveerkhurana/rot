import RotCore
import Foundation

/// Gives tools to models that can only exchange text: the Claude and Codex CLIs and the on-device model.
/// They answer either in plain words, which stream straight through, or with one JSON object naming tools.
enum TextTools {
    static func instructions(for tools: [ToolDefinition], webSearch: Bool = false) -> String {
        // A plain reply already is an answer, so offering a tool for it would only slow it down.
        let offered = tools.filter { $0.name != "answer_text" }
        guard !offered.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let list = offered.map { tool in
            let schema = (try? encoder.encode(tool.inputSchema)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return "- \(tool.name): \(tool.description)\n  arguments: \(schema)"
        }.joined(separator: "\n")
        let form = #"{"tools":[{"name":"<tool>","arguments":{…}}]}"#
        let choice = tools.count == 1
            ? "Reply with ONLY this JSON object, with no other words and no code fence:\n\(form)"
            : """
            Reply in exactly one of two ways:
            1. Plain spoken sentences, for an ordinary answer. No JSON, no markdown.
            2. To use tools, ONLY this JSON object, with no other words and no code fence:
            \(form)
            """
        let scope = webSearch ? "Search the web first when it helps, then answer." : "You have no other tools than these."
        let spoken = offered.contains { tool in
            let fields = tool.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
            return SpokenField.names.contains { fields[$0] != nil }
        } ? "\nWhen a tool has spoken_intro or spoken_answer, write it as the FIRST argument, in one or two short sentences. It is read aloud while you write the rest." : ""
        return "# Tools\n\(scope) \(choice)\(spoken)\n\n\(list)"
    }
}

/// Splits a text stream into spoken text and tool calls as it arrives.
struct TextToolParser {
    private var buffer = ""
    private var collectingJSON = false
    private var sentText = false
    private let expectsTools: Bool
    private var spoken = SpokenField()
    private var confirmedEnvelope = false
    private var byteCount = 0
    private var oversized = false

    init(expectsTools: Bool) {
        self.expectsTools = expectsTools
    }

    mutating func feed(_ delta: String) -> [BrainStreamChunk] {
        guard expectsTools else { return delta.isEmpty ? [] : [.textDelta(delta)] }
        byteCount += delta.utf8.count
        if byteCount > 2_097_152 { oversized = true; return [] }
        buffer += delta
        if collectingJSON { return collect(delta) }
        if !sentText {
            let start = buffer.drop(while: \.isWhitespace)
            guard let first = start.first else { return [] }
            if first == "{" || first == "`" {
                collectingJSON = true
                return collect(buffer)
            }
        }
        // Words first and then a tool call, despite being asked not to.
        if let call = buffer.range(of: #"(```(json)?\s*)?\{\s*"tools"\s*:"#, options: .regularExpression) {
            let text = String(buffer[..<call.lowerBound])
            buffer = String(buffer[call.lowerBound...])
            collectingJSON = true
            return emit(text) + collect(buffer)
        }
        // Hold back a tail that could be the start of one.
        let tail = buffer.suffix(24)
        if let hold = tail.firstIndex(where: { $0 == "{" || $0 == "`" }) {
            let text = String(buffer[..<hold])
            buffer = String(buffer[hold...])
            return emit(text)
        }
        defer { buffer = "" }
        return emit(buffer)
    }

    mutating func finish() throws -> [BrainStreamChunk] {
        defer { buffer = "" }
        if oversized { throw AppError(code: .providerUnavailable, userMessage: "The tool reply was too large.") }
        guard expectsTools, !buffer.isEmpty else { return [] }
        if let calls = Self.toolCalls(in: buffer) ?? Self.repairedDisplayCalls(in: buffer) {
            return calls.map(BrainStreamChunk.toolCall)
        }
        // The whole spoken answer already arrived. Losing the marks is better than replacing it with an error.
        // An intro only promises something, so there the error stands.
        if spoken.isComplete, buffer.contains("\"spoken_answer\"") { return [] }
        if buffer.range(of: #"\{\s*"tools"\s*:"#, options: .regularExpression) != nil {
            throw AppError(
                code: .providerUnavailable,
                userMessage: "The answer came back incomplete. Try again.",
                technicalDetail: "unreadable tool JSON, chars=\(buffer.count)",
                retryable: true
            )
        }
        return emit(buffer)
    }

    private mutating func collect(_ delta: String) -> [BrainStreamChunk] {
        let piece: String
        if confirmedEnvelope {
            piece = delta
        } else {
            guard buffer.prefix(512).range(of: #"^\s*(```(json)?\s*)?\{\s*"tools"\s*:\s*\["#, options: .regularExpression) != nil
            else { return [] }
            confirmedEnvelope = true
            piece = buffer
        }
        let words = spoken.feed(piece)
        return words.isEmpty ? [] : [.textDelta(words)]
    }

    private mutating func emit(_ text: String) -> [BrainStreamChunk] {
        guard !text.isEmpty else { return [] }
        sentText = true
        return [.textDelta(text)]
    }

    /// Only tools that draw on screen may run from a repaired reply. Anything else must arrive well formed.
    private static func repairedDisplayCalls(in text: String) -> [ToolCallDraft]? {
        guard let calls = repaired(text).flatMap(toolCalls),
              calls.allSatisfy({ ["point_on_screen", "annotate_overlay"].contains($0.name) }) else { return nil }
        return calls
    }

    /// Small models miscount brackets, add words after the object or put line breaks inside strings.
    /// Never completes a value that was cut off.
    static func repaired(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var out = "", open: [Character] = [], inString = false, escaped = false
        for character in text[start...] {
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                out += character.isNewline ? "\\n" : character == "\t" ? "\\t" : String(character)
                continue
            }
            switch character {
            case "\"": inString = true
            case "{": open.append("}")
            case "[": open.append("]")
            case "}", "]":
                // A missing inner bracket: close it before the outer one.
                guard let match = open.lastIndex(of: character) else { continue }
                while open.count - 1 > match { out.append(open.removeLast()) }
                open.removeLast()
            default: break
            }
            out.append(character)
            if open.isEmpty { return out }
        }
        let kept = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inString, let last = kept.last, "}]\"".contains(last) else { return nil }
        return kept + String(open.reversed())
    }

    static func toolCalls(in text: String) -> [ToolCallDraft]? {
        var json = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```"), json.hasSuffix("```"), json.count >= 6 {
            json = String(json.dropFirst(json.hasPrefix("```json") ? 7 : 3).dropLast(3))
        }
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)),
              let object = root.objectValue, object.count == 1,
              let items = object["tools"]?.arrayValue, !items.isEmpty, items.count <= 32 else { return nil }
        var calls: [ToolCallDraft] = []
        for item in items {
            guard let fields = item.objectValue, let name = fields["name"]?.stringValue,
                  !name.isEmpty, let args = fields["arguments"], args.objectValue != nil,
                  let raw = try? JSONEncoder().encode(args) else { return nil }
            calls.append(ToolCallDraft(callId: UUID().uuidString.lowercased(), name: name,
                argumentsJSON: String(decoding: raw, as: UTF8.self), parsedArguments: args))
        }
        return calls
    }
}

/// Reads the spoken words out of a tool call while the rest of it is still arriving, so nobody waits in silence for it.
struct SpokenField {
    static let names = ["spoken_intro", "spoken_answer"]
    private enum State { case searching, reading, done }
    private var state = State.searching
    private var found = false
    var isComplete: Bool { found && state == .done }
    private var seen = ""
    private var escape: String?
    private var units: [UInt16] = []

    mutating func feed(_ delta: String) -> String {
        switch state {
        case .done: return ""
        case .reading: return read(delta[...])
        case .searching:
            seen += delta
            guard let key = seen.range(of: #""spoken_(intro|answer)"\s*:\s*""#, options: .regularExpression) else {
                // It belongs at the start. Searching all of a long call again for every piece would be slow.
                if seen.utf8.count > 2_000 { state = .done }
                return ""
            }
            state = .reading
            found = true
            return read(seen[key.upperBound...])
        }
    }

    private mutating func read(_ text: Substring) -> String {
        var out = ""
        for character in text {
            if var pending = escape {
                pending.append(character)
                if pending.first == "u" {
                    guard pending.count == 5 else { escape = pending; continue }
                    units.append(UInt16(pending.dropFirst(), radix: 16) ?? 0xFFFD)
                    escape = nil
                    // Half of a surrogate pair waits for the other half.
                    if UTF16.isLeadSurrogate(units[units.count - 1]) { continue }
                    out += String(decoding: units, as: UTF16.self)
                    units = []
                } else {
                    escape = nil
                    if "ntr".contains(character) { out += " " } else if !"bf".contains(character) { out.append(character) }
                }
            } else if character == "\\" {
                escape = ""
            } else if character == "\"" {
                state = .done
                break
            } else {
                out.append(character)
            }
        }
        return out
    }
}
