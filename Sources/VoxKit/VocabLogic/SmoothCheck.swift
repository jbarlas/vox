import Foundation

/// Phrases a speaker uses to take back what they just said. A run of words
/// Smooth deleted is a legitimate backtrack, not a drop, when one of these
/// starts inside it or soon after it in the raw transcript (TECH-DESIGN §5.8).
///
/// The list is §5.8's plus the retractions `BacktrackingSuite` uses (design
/// review R2-S3): `SmoothCheckTests` runs the instant check on every case's
/// input against its ideal output and fails if any correction is reported
/// as a drop. Every cue is a cost, because an ordinary phrase that happens
/// to follow a real drop excuses it, so "or maybe" (kept-3 shows it lists
/// options) and "instead" are left out, and a bare "no" counts only at a
/// clause boundary.
public struct SelfCorrectionCues: Sendable, Equatable {
    /// §5.8's cues.
    public static let specified: [String] = [
        "i mean", "actually", "no wait", "wait", "sorry", "scratch that", "make it", "rather",
    ]

    /// Retractions the backtracking suite uses beyond §5.8 (R2-S3). "or
    /// actually" and "oh actually" are already matched by "actually"; they
    /// are listed so the label names the whole phrase.
    public static let extended: [String] = [
        "never mind", "forget it", "hold on", "let me rephrase", "maybe not", "or actually", "oh actually",
    ]

    /// The label reported for a clause-initial "no".
    public static let clauseNoLabel = "no (clause start)"

    public static let standard = SelfCorrectionCues(phrases: specified + extended, clauseNo: true)

    /// Matched as whole words, ignoring case and punctuation, as `WordDiff`
    /// compares words.
    public var phrases: [String]
    /// Whether "no" counts at a clause boundary: after a comma, or starting
    /// the transcript or a sentence. whisper.cpp sets a spoken correction off
    /// that way ("twenty minutes, no, half an hour"; "the blue one, no the
    /// black one"). Mid-clause it never counts: "we need no pricing page" is
    /// ordinary speech.
    public var clauseNo: Bool

    public init(phrases: [String], clauseNo: Bool) {
        self.phrases = phrases
        self.clauseNo = clauseNo
    }

    /// The first cue that starts at a word index in `window` of `tokens`.
    func cue(in tokens: [WordDiff.Token], startingWithin window: ClosedRange<Int>) -> String? {
        guard !tokens.isEmpty else { return nil }
        let lower = max(window.lowerBound, 0)
        let upper = min(window.upperBound, tokens.count - 1)
        guard lower <= upper else { return nil }
        let keys = tokens.map(\.key)
        let keyed = phrases.map { WordDiff.tokens($0).map(\.key) }
        for start in lower...upper {
            for (index, cue) in keyed.enumerated() where !cue.isEmpty && start + cue.count <= keys.count {
                if Array(keys[start..<(start + cue.count)]) == cue { return phrases[index] }
            }
            if clauseNo, keys[start] == "no", Self.startsClause(tokens, at: start) {
                return Self.clauseNoLabel
            }
        }
        return nil
    }

    /// Whether the word at `index` starts the text or follows a comma or a
    /// sentence end (closing quotes and brackets ignored).
    static func startsClause(_ tokens: [WordDiff.Token], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = tokens[index - 1].display.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]"))
        guard let last = previous.last else { return false }
        return [",", ".", "!", "?", "…"].contains(last)
    }
}

/// The instant, text-only Smooth check for a flagged dictation (FR-6.4,
/// TECH-DESIGN §5.8): did Smooth drop words the speaker meant to keep?
///
/// It aligns the raw transcript R (reference) with the delivered output O
/// (hypothesis) and looks at each run of consecutive deleted words. A run
/// with 4 or more words that aren't fillers is a Smooth drop unless a
/// `SelfCorrectionCues` cue starts inside it or within 12 words after it in
/// R: that marks a correction the speaker made and Smooth resolved. Needs no
/// audio, no ground truth and no model.
public enum SmoothCheck {
    /// Deleted runs with fewer non-filler words are ignored: tidying ("so
    /// basically uh") is Smooth's job.
    public static let minimumRunWords = 4
    /// How far past a run's last word a cue may start and still cover it.
    public static let cueWindowWords = 12

    public struct Run: Sendable, Equatable {
        /// Word indices into R, as `WordDiff` tokenizes it, inclusive.
        public var wordRange: ClosedRange<Int>
        /// The deleted words, as written in R.
        public var text: String
        /// The cue that excused the run, or nil for a suspected drop.
        public var cue: String?
    }

    public struct Result: Sendable, Equatable {
        /// Every deleted run long enough to judge, in R order.
        public var runs: [Run]
        /// Some run had no cue: Smooth likely dropped content.
        public var smoothSuspect: Bool { runs.contains { $0.cue == nil } }
        /// The text of each uncovered run, for the issue snapshot.
        public var deleted: [String] { runs.filter { $0.cue == nil }.map(\.text) }
    }

    public static func check(
        raw: String, output: String, cues: SelfCorrectionCues = .standard
    ) -> Result {
        let rawTokens = WordDiff.tokens(raw)
        let ops = WordDiff.align(reference: raw, hypothesis: output)

        var runs: [Run] = []
        var refIndex = 0
        var runStart: Int?
        func closeRun() {
            defer { runStart = nil }
            guard let start = runStart, refIndex > start else { return }
            let range = start...(refIndex - 1)
            let words = rawTokens[range].filter { !TextCleanup.fillerWords.contains($0.key) }
            guard words.count >= minimumRunWords else { return }
            let cue = cues.cue(in: rawTokens, startingWithin: start...(range.upperBound + cueWindowWords))
            let text = rawTokens[range].map(\.display).joined(separator: " ")
            runs.append(Run(wordRange: range, text: text, cue: cue))
        }
        for op in ops {
            switch op {
            case .delete:
                if runStart == nil { runStart = refIndex }
                refIndex += 1
            case .same, .substitute:
                closeRun()
                refIndex += 1
            case .insert:
                closeRun()
            }
        }
        closeRun()
        return Result(runs: runs)
    }
}
