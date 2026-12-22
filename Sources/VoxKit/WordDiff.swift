import Foundation

/// Word-level alignment of two transcripts: word error rate plus a readable
/// diff. Words compare case- and punctuation-insensitively ("Hello," ==
/// "hello"), the usual normalisation for WER, but the diff shows them as
/// written.
public enum WordDiff {
    public enum Op: Sendable, Equatable {
        case same(String)
        case substitute(String, String)
        /// Only in the hypothesis.
        case insert(String)
        /// Only in the reference.
        case delete(String)
    }

    public struct Score: Codable, Sendable, Equatable {
        /// Words in the reference.
        public var words: Int
        public var substitutions: Int
        public var insertions: Int
        public var deletions: Int

        public init(words: Int = 0, substitutions: Int = 0, insertions: Int = 0, deletions: Int = 0) {
            self.words = words
            self.substitutions = substitutions
            self.insertions = insertions
            self.deletions = deletions
        }

        public var edits: Int { substitutions + insertions + deletions }

        /// edits / reference words. 0 when both are empty; 1 per inserted
        /// word when only the reference is empty.
        public var wer: Double {
            guard words > 0 else { return edits == 0 ? 0 : Double(edits) }
            return Double(edits) / Double(words)
        }

        public static func + (lhs: Score, rhs: Score) -> Score {
            Score(
                words: lhs.words + rhs.words,
                substitutions: lhs.substitutions + rhs.substitutions,
                insertions: lhs.insertions + rhs.insertions,
                deletions: lhs.deletions + rhs.deletions
            )
        }
    }

    struct Token {
        let display: String
        let key: String
    }

    static func tokens(_ text: String) -> [Token] {
        text.split(whereSeparator: { $0.isWhitespace }).compactMap { word in
            let display = String(word)
            let key = display.lowercased().unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" }
                .map(String.init).joined()
                .trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            return key.isEmpty ? nil : Token(display: display, key: key)
        }
    }

    /// Minimum-edit alignment of `hypothesis` against `reference`.
    public static func align(reference: String, hypothesis: String) -> [Op] {
        let ref = tokens(reference)
        let hyp = tokens(hypothesis)
        let n = ref.count
        let m = hyp.count
        // cost[i][j]: edits to turn ref[..<i] into hyp[..<j].
        var cost = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { cost[i][0] = i }
        for j in 0...m { cost[0][j] = j }
        if n > 0, m > 0 {
            for i in 1...n {
                for j in 1...m {
                    let match = ref[i - 1].key == hyp[j - 1].key
                    cost[i][j] = min(
                        cost[i - 1][j - 1] + (match ? 0 : 1),
                        cost[i - 1][j] + 1,
                        cost[i][j - 1] + 1
                    )
                }
            }
        }
        var ops: [Op] = []
        var i = n
        var j = m
        // On a tie, an exact match first, then a lone deletion or insertion,
        // then a substitution: keeps shared words lined up, so "Lightswitch
        // build today" vs "light switch build" reads as a split word plus a
        // dropped "today", not three substitutions.
        while i > 0 || j > 0 {
            if i > 0, j > 0, ref[i - 1].key == hyp[j - 1].key, cost[i][j] == cost[i - 1][j - 1] {
                ops.append(.same(hyp[j - 1].display))
                i -= 1
                j -= 1
            } else if i > 0, cost[i][j] == cost[i - 1][j] + 1 {
                ops.append(.delete(ref[i - 1].display))
                i -= 1
            } else if j > 0, cost[i][j] == cost[i][j - 1] + 1 {
                ops.append(.insert(hyp[j - 1].display))
                j -= 1
            } else {
                ops.append(.substitute(ref[i - 1].display, hyp[j - 1].display))
                i -= 1
                j -= 1
            }
        }
        return ops.reversed()
    }

    public static func score(_ ops: [Op]) -> Score {
        ops.reduce(into: Score()) { score, op in
            switch op {
            case .same: score.words += 1
            case .substitute: score.words += 1; score.substitutions += 1
            case .delete: score.words += 1; score.deletions += 1
            case .insert: score.insertions += 1
            }
        }
    }

    public static func score(reference: String, hypothesis: String) -> Score {
        score(align(reference: reference, hypothesis: hypothesis))
    }

    /// `the [-cat-]{+bat+} sat`: reference-only words in `[-…-]`,
    /// hypothesis-only in `{+…+}` (git's word-diff notation). Runs of
    /// changes are grouped.
    public static func render(_ ops: [Op]) -> String {
        var parts: [String] = []
        var removed: [String] = []
        var added: [String] = []
        func flush() {
            if !removed.isEmpty { parts.append("[-" + removed.joined(separator: " ") + "-]") }
            if !added.isEmpty { parts.append("{+" + added.joined(separator: " ") + "+}") }
            removed = []
            added = []
        }
        for op in ops {
            switch op {
            case .same(let word):
                flush()
                parts.append(word)
            case .substitute(let old, let new):
                removed.append(old)
                added.append(new)
            case .delete(let old): removed.append(old)
            case .insert(let new): added.append(new)
            }
        }
        flush()
        return parts.joined(separator: " ")
    }
}
