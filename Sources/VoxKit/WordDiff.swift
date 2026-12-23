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

    /// One word of a transcript, as `words(_:)` splits it.
    public struct Word: Sendable, Equatable {
        /// As written, punctuation included ("Zephyrine's,").
        public let display: String
        /// What words compare by: lowercased letters and digits, plus
        /// apostrophes inside the word ("zephyrine's").
        public let key: String
        /// Where `display` sits in the transcript, in UTF-16 code units
        /// (`NSString`/`NSRange` offsets), so a caller can highlight it.
        public let utf16Range: Range<Int>

        public init(display: String, key: String, utf16Range: Range<Int>) {
            self.display = display
            self.key = key
            self.utf16Range = utf16Range
        }
    }

    /// The one tokenizer for transcript words: whitespace-separated runs,
    /// dropping any run with no letter or digit (a lone "-" or "…"). Every
    /// word index in Vox (alignment, the words sidecar, vocabulary matches)
    /// is an index into this array.
    public static func words(_ text: String) -> [Word] {
        var result: [Word] = []
        var offset = 0
        var runStart: String.Index?
        var runOffset = 0
        func close(at end: String.Index, endOffset: Int) {
            guard let start = runStart else { return }
            let display = String(text[start..<end])
            let key = Self.key(display)
            if !key.isEmpty {
                result.append(Word(display: display, key: key, utf16Range: runOffset..<endOffset))
            }
            runStart = nil
        }
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isWhitespace {
                close(at: index, endOffset: offset)
            } else if runStart == nil {
                runStart = index
                runOffset = offset
            }
            offset += character.utf16.count
            index = text.index(after: index)
        }
        close(at: text.endIndex, endOffset: offset)
        return result
    }

    /// A word as `tokens(_:)` returns it: `display` and `key` only.
    /// Kept for callers written before `words(_:)` (PR #65's pure logic).
    struct Token {
        let display: String
        let key: String
    }

    /// Compatibility shim: exactly `words(_:)` without the ranges, so code
    /// that predates the word-index API compiles and behaves as before.
    static func tokens(_ text: String) -> [Token] {
        words(text).map { Token(display: $0.display, key: $0.key) }
    }

    static func key(_ display: String) -> String {
        display.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" }
            .map(String.init).joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "'"))
    }

    /// An alignment step that says which words it is about: indices into
    /// the reference's and the hypothesis's `words(_:)`.
    public enum IndexedOp: Sendable, Equatable {
        case same(reference: Int, hypothesis: Int)
        case substitute(reference: Int, hypothesis: Int)
        /// Only in the hypothesis.
        case insert(hypothesis: Int)
        /// Only in the reference.
        case delete(reference: Int)

        public var referenceIndex: Int? {
            switch self {
            case .same(let r, _), .substitute(let r, _), .delete(let r): return r
            case .insert: return nil
            }
        }

        public var hypothesisIndex: Int? {
            switch self {
            case .same(_, let h), .substitute(_, let h), .insert(let h): return h
            case .delete: return nil
            }
        }
    }

    /// Minimum-edit alignment of `hypothesis` against `reference`.
    public static func align(reference: String, hypothesis: String) -> [Op] {
        let ref = words(reference)
        let hyp = words(hypothesis)
        return alignIndexed(reference: ref, hypothesis: hyp).map { op in
            switch op {
            case .same(_, let h): return .same(hyp[h].display)
            case .substitute(let r, let h): return .substitute(ref[r].display, hyp[h].display)
            case .insert(let h): return .insert(hyp[h].display)
            case .delete(let r): return .delete(ref[r].display)
            }
        }
    }

    /// `align`, carrying word indices instead of text.
    public static func alignIndexed(reference: String, hypothesis: String) -> [IndexedOp] {
        alignIndexed(reference: words(reference), hypothesis: words(hypothesis))
    }

    /// Words compare by `key`.
    public static func alignIndexed(reference ref: [Word], hypothesis hyp: [Word]) -> [IndexedOp] {
        alignKeys(reference: ref.map(\.key), hypothesis: hyp.map(\.key))
    }

    /// Inputs up to this many DP cells get the full alignment (every
    /// dictation does); longer ones, a meeting's whole transcript, get
    /// `alignKeysLinear`, whose time and memory grow linearly.
    static let fullAlignmentCells = 1_000_000

    static func alignKeys(reference ref: [String], hypothesis hyp: [String]) -> [IndexedOp] {
        if (ref.count + 1) * (hyp.count + 1) > fullAlignmentCells {
            return alignKeysLinear(reference: ref, hypothesis: hyp)
        }
        return alignKeysFull(reference: ref, hypothesis: hyp)
    }

    /// Two pointers over both lists: equal words pair up as they come; at a
    /// difference, a full alignment of the next `window` words on each side
    /// decides the edits up to its first shared word, and the walk resumes
    /// there. O((n + m) · window²) time, O(window²) extra memory. Between
    /// differences more than `window` words apart it is exactly the full
    /// alignment's result; a longer run of changes is paired within each
    /// window.
    static func alignKeysLinear(reference ref: [String], hypothesis hyp: [String], window: Int = 64) -> [IndexedOp] {
        let n = ref.count
        let m = hyp.count
        var ops: [IndexedOp] = []
        ops.reserveCapacity(max(n, m))
        var i = 0
        var j = 0
        while i < n, j < m {
            if ref[i] == hyp[j] {
                ops.append(.same(reference: i, hypothesis: j))
                i += 1
                j += 1
                continue
            }
            let local = alignKeysFull(reference: Array(ref[i..<min(n, i + window)]), hypothesis: Array(hyp[j..<min(m, j + window)]))
            var usedRef = 0
            var usedHyp = 0
            for op in local {
                switch op {
                case .same(let r, let h):
                    ops.append(.same(reference: i + r, hypothesis: j + h))
                    usedRef = r + 1
                    usedHyp = h + 1
                case .substitute(let r, let h):
                    ops.append(.substitute(reference: i + r, hypothesis: j + h))
                    usedRef = r + 1
                    usedHyp = h + 1
                case .delete(let r):
                    ops.append(.delete(reference: i + r))
                    usedRef = r + 1
                case .insert(let h):
                    ops.append(.insert(hypothesis: j + h))
                    usedHyp = h + 1
                }
                if case .same = op { break }
            }
            i += usedRef
            j += usedHyp
        }
        while i < n { ops.append(.delete(reference: i)); i += 1 }
        while j < m { ops.append(.insert(hypothesis: j)); j += 1 }
        return ops
    }

    static func alignKeysFull(reference ref: [String], hypothesis hyp: [String]) -> [IndexedOp] {
        let n = ref.count
        let m = hyp.count
        // cost[i][j]: edits to turn ref[..<i] into hyp[..<j].
        var cost = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { cost[i][0] = i }
        for j in 0...m { cost[0][j] = j }
        if n > 0, m > 0 {
            for i in 1...n {
                for j in 1...m {
                    let match = ref[i - 1] == hyp[j - 1]
                    cost[i][j] = min(
                        cost[i - 1][j - 1] + (match ? 0 : 1),
                        cost[i - 1][j] + 1,
                        cost[i][j - 1] + 1
                    )
                }
            }
        }
        var ops: [IndexedOp] = []
        var i = n
        var j = m
        // On a tie, an exact match first, then a lone deletion or insertion,
        // then a substitution: keeps shared words lined up, so "Lightswitch
        // build today" vs "light switch build" reads as a split word plus a
        // dropped "today", not three substitutions.
        while i > 0 || j > 0 {
            if i > 0, j > 0, ref[i - 1] == hyp[j - 1], cost[i][j] == cost[i - 1][j - 1] {
                ops.append(.same(reference: i - 1, hypothesis: j - 1))
                i -= 1
                j -= 1
            } else if i > 0, cost[i][j] == cost[i - 1][j] + 1 {
                ops.append(.delete(reference: i - 1))
                i -= 1
            } else if j > 0, cost[i][j] == cost[i][j - 1] + 1 {
                ops.append(.insert(hypothesis: j - 1))
                j -= 1
            } else {
                ops.append(.substitute(reference: i - 1, hypothesis: j - 1))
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
