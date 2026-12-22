import Foundation

/// Normalizes LLM output for natural speech and filters ASR silence hallucinations.
public enum SpeechTextNormalizer {
    private static let fencedCodeRegex = try! NSRegularExpression(pattern: #"```[\s\S]*?```"#)
    private static let inlineCodeRegex = try! NSRegularExpression(pattern: #"`([^`]+)`"#)
    private static let markdownLinkRegex = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)]+)\)"#)
    private static let rawURLRegex = try! NSRegularExpression(pattern: #"https?://([A-Za-z0-9.-]+)(?:/\S*)?"#)
    private static let headingBulletRegex = try! NSRegularExpression(pattern: #"(?m)^\s{0,3}(?:#{1,6}\s+|[-*+]\s+|\d+\.\s+)"#)
    private static let emphasisRegex = try! NSRegularExpression(pattern: #"(\*\*|__|\*|_)(.*?)\1"#)
    private static let multiSpaceRegex = try! NSRegularExpression(pattern: #"\s+"#)
    private static let latexBlockRegex = try! NSRegularExpression(pattern: #"\$\$[\s\S]*?\$\$"#)
    private static let latexInlineRegex = try! NSRegularExpression(pattern: #"\$(?!\d)([^$\n]+)\$"#)

    private static let hallucinations: Set<String> = [
        "thank you for watching",
        "thank you for watching.",
        "thanks for watching",
        "thanks for watching.",
        "subtitles by the amara.org community",
        "please subscribe",
        "please like and subscribe",
        "you",
        "."
    ]

    public static func sanitizeForSpeech(_ input: String) -> String {
        var text = input
        text = replace(fencedCodeRegex, in: text, with: " a code block ")
        text = replace(latexBlockRegex, in: text, with: " an equation ")
        text = replace(latexInlineRegex, in: text, with: "$1")
        text = replace(markdownLinkRegex, in: text, with: "$1")
        text = replace(rawURLRegex, in: text, with: "$1")
        text = replace(inlineCodeRegex, in: text, with: "$1")
        text = replace(headingBulletRegex, in: text, with: "")
        // Apply twice to unwrap nested emphasis (**_word_**).
        text = replace(emphasisRegex, in: text, with: "$2")
        text = replace(emphasisRegex, in: text, with: "$2")
        text = text.replacingOccurrences(of: "```", with: "")
            .replacingOccurrences(of: "~~", with: "")
            .replacingOccurrences(of: "|", with: " ")
        text = replace(multiSpaceRegex, in: text, with: " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isLikelyHallucination(_ transcript: String, speechDurationMs: Int? = nil) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let alphaNum = trimmed.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        if !alphaNum { return true }
        if let speechDurationMs, speechDurationMs < 180 {
            return true
        }
        let normalized = trimmed.lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        return hallucinations.contains(normalized)
            || hallucinations.contains(trimmed.lowercased())
    }

    /// Maps user speed multiplier (0.75...1.5) onto AVSpeechSynthesizer's non-linear curve
    /// so 1.0x sounds natural and 1.5x stays intelligible instead of chipmunk-distorted.
    public static func mapAppleSpeechRate(_ speed: Double) -> Float {
        let clamped = min(1.75, max(0.6, speed))
        let base: Double = 0.50
        let mapped: Double
        if clamped >= 1.0 {
            mapped = base + (clamped - 1.0) * 0.24
        } else {
            mapped = base - (1.0 - clamped) * 0.28
        }
        return Float(min(0.72, max(0.32, mapped)))
    }

    /// Breaks text cleanly at sentence boundaries without cutting mid-abbreviation (`Dr.`, `e.g.`).
    public static func splitSentences(_ text: String, maxChunkChars: Int = 220) -> [String] {
        let clean = sanitizeForSpeech(text)
        guard !clean.isEmpty else { return [] }
        let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "prof.", "e.g.", "i.e.", "vs.", "etc.", "st."]
        var sentences: [String] = []
        var current = ""

        let words = clean.split(separator: " ", omittingEmptySubsequences: true)
        for (idx, wordSub) in words.enumerated() {
            let word = String(wordSub)
            if !current.isEmpty { current.append(" ") }
            current.append(word)
            let lastChar = word.last
            let endsSentence = lastChar == "." || lastChar == "!" || lastChar == "?"
            let lower = word.lowercased()
            let isAbbrev = abbreviations.contains(lower)
            let isLast = idx == words.count - 1
            if (endsSentence && !isAbbrev) || current.count >= maxChunkChars || isLast {
                let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { sentences.append(piece) }
                current = ""
            }
        }
        return sentences
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

/// Streaming clause/sentence buffer for feeding LLM `text.delta` chunks immediately to TTS.
public struct SentenceStreamBuffer: Sendable {
    private var buffer = ""
    private let minWordsForClauseFlush: Int

    public init(minWordsForClauseFlush: Int = 6) {
        self.minWordsForClauseFlush = max(3, minWordsForClauseFlush)
    }

    public mutating func push(_ delta: String) -> [String] {
        guard !delta.isEmpty else { return [] }
        buffer.append(delta)
        var emitted: [String] = []

        while let cutIndex = nextFlushBoundary(in: buffer) {
            let raw = String(buffer[..<cutIndex])
            buffer = String(buffer[cutIndex...]).trimmingCharacters(in: .newlines)
            if buffer.hasPrefix(" ") {
                buffer = String(buffer.drop(while: { $0 == " " }))
            }
            let spoken = SpeechTextNormalizer.sanitizeForSpeech(raw)
            if !spoken.isEmpty {
                emitted.append(spoken)
            }
        }
        return emitted
    }

    public mutating func flush() -> [String] {
        let remaining = SpeechTextNormalizer.sanitizeForSpeech(buffer)
        buffer = ""
        return remaining.isEmpty ? [] : [remaining]
    }

    public mutating func reset() {
        buffer = ""
    }

    private func nextFlushBoundary(in text: String) -> String.Index? {
        let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "prof.", "e.g.", "i.e.", "vs.", "etc."]
        var wordCount = 0
        var inWord = false
        var currentWord = ""

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch.isWhitespace {
                if inWord {
                    inWord = false
                    currentWord = ""
                }
            } else {
                if !inWord {
                    inWord = true
                    wordCount += 1
                }
                currentWord.append(ch)
            }

            let next = text.index(after: idx)
            let atBoundary = next == text.endIndex || text[next].isWhitespace
            if atBoundary {
                if ch == "!" || ch == "?" {
                    return next
                }
                if ch == "." && !abbreviations.contains(currentWord.lowercased()) {
                    // Wait if dot is trailing end of stream with no following space yet? Allow newline or space.
                    if next < text.endIndex && (text[next].isWhitespace || text[next] == "\n") {
                        return next
                    }
                }
                if (ch == "," || ch == ";" || ch == ":" || ch == "\n") && wordCount >= minWordsForClauseFlush {
                    return next
                }
            }
            idx = next
        }
        return nil
    }
}
