import Foundation

public enum DictationToneProfile: String, Codable, Equatable, Sendable {
    case developer
    case chat
    case document
}

public enum VoiceMicroCommand: Equatable, Sendable {
    case scratchThat
    case newLine
    case newParagraph
    case pressEnter
    case selectAll
    case askRot(String)
}

public struct DictionaryEntry: Codable, Equatable, Sendable {
    public let canonical: String
    public let variants: [String]

    public init(canonical: String, variants: [String] = []) {
        self.canonical = canonical
        self.variants = variants
    }
}

public struct TextSnippet: Codable, Equatable, Sendable {
    public let trigger: String
    public let expansion: String

    public init(trigger: String, expansion: String) {
        self.trigger = trigger
        self.expansion = expansion
    }
}

public struct CleanedDictation: Equatable, Sendable {
    public let text: String
    public let command: VoiceMicroCommand?
    public let profile: DictationToneProfile

    public init(text: String, command: VoiceMicroCommand? = nil, profile: DictationToneProfile) {
        self.text = text
        self.command = command
        self.profile = profile
    }
}

/// Deterministic post-ASR cleaner: micro-commands, filler stripping, snippets,
/// dictionary replacements, app-aware casing/punctuation, and smart leading spacing.
public struct TextCleaner: Sendable {
    public var dictionary: [DictionaryEntry]
    public var snippets: [TextSnippet]
    public var stripFillers: Bool

    public init(
        dictionary: [DictionaryEntry] = [],
        snippets: [TextSnippet] = [],
        stripFillers: Bool = true
    ) {
        self.dictionary = dictionary
        self.snippets = snippets
        self.stripFillers = stripFillers
    }

    public static func toneProfile(for bundleId: String?) -> DictationToneProfile {
        guard let id = bundleId?.lowercased() else { return .document }
        let developerIds = [
            "com.microsoft.vscode",
            "com.todesktop.230313mzl4w4u92", // Cursor
            "com.apple.dt.xcode",
            "com.googlecode.iterm2",
            "com.apple.terminal",
            "dev.warp.warp-stable",
            "net.kovidgoyal.kitty",
            "com.mitchellh.ghostty",
            "com.jetbrains."
        ]
        if developerIds.contains(where: { id == $0 || id.hasPrefix($0) }) {
            return .developer
        }
        let chatIds = [
            "com.tinyspeck.slackmacgap",
            "com.hnc.discord",
            "net.whatsapp.whatsapp",
            "com.apple.mobilesms",
            "ru.keepcoder.telegram"
        ]
        if chatIds.contains(id) {
            return .chat
        }
        return .document
    }

    public func clean(
        _ raw: String,
        targetBundleId: String? = nil,
        precedingText: String? = nil,
        interpretCommands: Bool = true
    ) -> CleanedDictation {
        let profile = Self.toneProfile(for: targetBundleId)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CleanedDictation(text: "", command: nil, profile: profile)
        }

        if let command = Self.parseMicroCommand(trimmed) {
            if !interpretCommands { return CleanedDictation(text: trimmed, profile: profile) }
            return CleanedDictation(text: "", command: command, profile: profile)
        }

        // Exact snippet expansion (case-insensitive, stripping trailing period).
        let snippetKey = trimmed.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        if let snippet = snippets.first(where: { $0.trigger.lowercased() == snippetKey }) {
            return CleanedDictation(
                text: Self.applyLeadingSpace(snippet.expansion, precedingText: precedingText),
                command: nil,
                profile: profile
            )
        }

        var text = trimmed
        if stripFillers {
            text = Self.removeFillersAndStutters(text)
        }
        if interpretCommands { text = Self.applyInlineFormattingCommands(text, developerMode: profile == .developer) }
        text = Self.applyDictionary(text, entries: dictionary)
        text = Self.normalizeTone(text, profile: profile, precedingText: precedingText)
        text = Self.applyLeadingSpace(text, precedingText: precedingText)

        return CleanedDictation(text: text, command: nil, profile: profile)
    }

    public static func parseMicroCommand(_ raw: String) -> VoiceMicroCommand? {
        let lowered = raw.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        if let call = ["ask rot "].first(where: lowered.hasPrefix) {
            let prompt = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(call.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty {
                return .askRot(prompt)
            }
        }
        switch lowered {
        case "scratch that", "delete that", "undo that": return .scratchThat
        case "new line", "newline": return .newLine
        case "new paragraph": return .newParagraph
        case "press enter", "send it", "hit enter": return .pressEnter
        case "select all": return .selectAll
        default: return nil
        }
    }

    private static let fillerRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:um+|uh+|er+|ah+|hmm+)\b[,\s]*"#
    )
    private static let stutterRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(\w+)\s+\1\b"#
    )
    private static let camelRegex = try! NSRegularExpression(
        pattern: #"(?i)\bcamel case\s+([a-z0-9]+(?:\s+[a-z0-9]+){0,3})\b"#
    )
    private static let snakeRegex = try! NSRegularExpression(
        pattern: #"(?i)\bsnake case\s+([a-z0-9]+(?:\s+[a-z0-9]+){0,3})\b"#
    )
    private static let multiSpaceRegex = try! NSRegularExpression(pattern: #"[ \t]{2,}"#)

    private static func removeFillersAndStutters(_ input: String) -> String {
        var text = input
        text = replace(fillerRegex, in: text, with: "")
        text = replace(stutterRegex, in: text, with: "$1")
        text = replace(multiSpaceRegex, in: text, with: " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func applyInlineFormattingCommands(_ input: String, developerMode: Bool) -> String {
        var text = input
            .replacingOccurrences(of: "(?i)\\s*\\bnew paragraph\\b\\s*", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)\\s*\\bnew line\\b\\s*", with: "\n", options: .regularExpression)

        if developerMode {
            text = transformRegex(camelRegex, in: text) { captured in
                let parts = captured.lowercased().split(separator: " ")
                guard let first = parts.first else { return captured }
                let rest = parts.dropFirst().map { $0.capitalized }
                return String(first) + rest.joined()
            }
            text = transformRegex(snakeRegex, in: text) { captured in
                captured.lowercased().split(separator: " ").joined(separator: "_")
            }
        }
        return text
    }

    private static func applyDictionary(_ input: String, entries: [DictionaryEntry]) -> String {
        guard !entries.isEmpty else { return input }
        var text = input
        for entry in entries {
            let targets = [entry.canonical] + entry.variants
            for variant in targets where !variant.isEmpty {
                let escaped = NSRegularExpression.escapedPattern(for: variant)
                if let regex = try? NSRegularExpression(pattern: "(?i)\\b\(escaped)\\b") {
                    let range = NSRange(text.startIndex..<text.endIndex, in: text)
                    text = regex.stringByReplacingMatches(
                        in: text,
                        options: [],
                        range: range,
                        withTemplate: NSRegularExpression.escapedTemplate(for: entry.canonical)
                    )
                }
            }
        }
        return text
    }

    private static func normalizeTone(_ input: String, profile: DictationToneProfile, precedingText: String?) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // If continuing mid-sentence, lowercase first letter (unless developer mode or acronym).
        if profile != .developer, let prev = precedingText?.trimmingCharacters(in: .whitespaces), !prev.isEmpty {
            let last = prev.last!
            let continuesSentence = ![".", "!", "?", "\n", ":"].contains(last)
            if continuesSentence, let first = text.first, first.isUppercase {
                let firstWord = text.split(separator: " ").first.map(String.init) ?? ""
                let isAcronym = firstWord.count > 1 && firstWord == firstWord.uppercased()
                if !isAcronym && firstWord != "I" && !firstWord.hasPrefix("I'") {
                    text.replaceSubrange(text.startIndex...text.startIndex, with: first.lowercased())
                }
            }
        } else if profile == .document, let first = text.first, first.isLowercase {
            text.replaceSubrange(text.startIndex...text.startIndex, with: first.uppercased())
        }

        if profile == .chat {
            // Drop lone trailing period on short casual messages.
            let wordCount = text.split(separator: " ").count
            if wordCount <= 12 && text.hasSuffix(".") && !text.hasSuffix("..") {
                text.removeLast()
            }
        }
        return text
    }

    private static func applyLeadingSpace(_ text: String, precedingText: String?) -> String {
        guard !text.isEmpty, let prev = precedingText, let last = prev.last else {
            return text
        }
        if last.isWhitespace || ["(", "[", "{", "\"", "'", "/", "-"].contains(last) {
            return text
        }
        if text.hasPrefix("\n") || [".", ",", "!", "?", ":", ";", ")", "]"].contains(text.first!) {
            return text
        }
        return " " + text
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func transformRegex(
        _ regex: NSRegularExpression,
        in text: String,
        transform: (String) -> String
    ) -> String {
        var result = text
        let matches = regex.matches(in: result, options: [], range: NSRange(result.startIndex..<result.endIndex, in: result))
        for match in matches.reversed() {
            guard match.numberOfRanges >= 2,
                  let fullRange = Range(match.range(at: 0), in: result),
                  let captureRange = Range(match.range(at: 1), in: result) else { continue }
            let replacement = transform(String(result[captureRange]))
            result.replaceSubrange(fullRange, with: replacement)
        }
        return result
    }
}
