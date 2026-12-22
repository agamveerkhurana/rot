import Foundation

/// Works out when each word of a spoken line is heard. The voice model only makes sound, so long words are given more
/// of the time in which there is a voice, and pauses belong to nobody.
public enum WordTiming {
    /// Seconds from the start of `samples` for each word of `text`, split at spaces.
    public static func starts(of text: String, in samples: [Float], rate: Double) -> [Double] {
        let words = text.split(whereSeparator: \.isWhitespace)
        let size = max(1, Int(rate / 100))
        guard !words.isEmpty, samples.count >= size else { return words.map { _ in 0 } }
        let energy = stride(from: 0, to: samples.count - size + 1, by: size).map { start in
            (samples[start..<start + size].reduce(0) { $0 + $1 * $1 } / Float(size)).squareRoot()
        }
        let floor = (energy.max() ?? 0) * 0.06
        // Time with a voice in it, up to each hundredth of a second.
        var voiced: [Double] = [], sum = 0.0
        for level in energy { sum += level > floor ? 1 : 0; voiced.append(sum) }
        guard sum > 0 else { return words.map { _ in 0 } }
        let weights = words.map(weight), total = weights.reduce(0, +)
        // Where a voice comes back after a pause of 80 ms or more.
        var returns: [Int] = [], quiet = 0
        for (i, level) in energy.enumerated() {
            if level > floor { if quiet >= 8 { returns.append(i) }; quiet = 0 } else { quiet += 1 }
        }
        var before = 0.0, place = 0, last = 0
        return weights.enumerated().map { i, weight in
            let due = before / total * sum
            before += weight
            while place < voiced.count - 1, voiced[place] <= due { place += 1 }
            var start = place
            // After a comma or full stop the next word begins where the pause ends.
            if i > 0, let mark = words[i - 1].last, ",.;:!?…".contains(mark),
               let near = returns.min(by: { abs($0 - place) < abs($1 - place) }), abs(near - place) < 45 { start = near }
            last = max(last, start)
            return Double(last) / 100
        }
    }

    /// Roughly how long a word takes to say: a sound per letter, and figures are read out as words.
    private static func weight(_ word: Substring) -> Double {
        word.reduce(1.2) { sum, c in
            if c.isNumber { return sum + 3.2 }
            if "$€£%@&".contains(c) { return sum + 4 }
            if "aeiouyAEIOUY".contains(c) { return sum + 1.25 }
            return c.isLetter ? sum + 0.85 : sum
        }
    }
}
