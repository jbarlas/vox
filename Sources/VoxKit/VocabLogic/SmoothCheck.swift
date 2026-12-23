import Foundation

/// Phrases a speaker uses to take back what they just said. A run of words
/// Smooth deleted is a legitimate backtrack, not a drop, when one of these
/// starts inside it or soon after it in the raw transcript (TECH-DESIGN §5.8).
///
/// The list is §5.8's plus the retractions `BacktrackingSuite` uses (design
/// review R2-S3): `SmoothCheckTests` runs the instant check on every case's
/// input against its ideal output and fails if any correction is reported
/// as a drop. Every cue is a cost, because an ordinary phrase that happens
/// to sit in or after a real drop excuses it. So:
/// - a cue counts only at a clause boundary: it starts the text or a
///   sentence, follows a comma or a filler ("eh never mind"), or is itself
///   followed by a comma. "I'd rather we keep the page" and "we actually
///   need it" are ordinary speech, not corrections;
/// - "or maybe" (kept-3 shows it lists options) and "instead" are left out;
/// - a bare "no" also needs a correction shape after it (`isCorrectionNo`).
public struct SelfCorrectionCues: Sendable, Equatable {
    /// §5.8's cues.
    public static let specified: [String] = [
        "i mean", "actually", "no wait", "wait", "sorry", "scratch that", "make it", "rather",
    ]

    /// Retractions the backtracking suite uses beyond §5.8 (R2-S3). "or
    /// actually", "oh actually" and "or rather" are listed so they count
    /// after a comma ("Tuesday, or rather Wednesday"), where the single
    /// word's own boundary check wouldn't.
    public static let extended: [String] = [
        "never mind", "forget it", "hold on", "let me rephrase", "maybe not", "or actually", "oh actually",
        "or rather",
    ]

    /// The label reported for a clause-initial "no".
    public static let clauseNoLabel = "no (clause start)"

    public static let standard = SelfCorrectionCues(phrases: specified + extended, clauseNo: true)

    /// Matched as whole words, ignoring case and punctuation, as `WordDiff`
    /// compares words.
    public var phrases: [String]
    /// Whether "no" counts at a clause boundary (after a comma, a filler, or
    /// starting the text or a sentence) when it is shaped like a correction:
    /// whisper.cpp writes "twenty minutes, no, half an hour", "the blue one,
    /// no the black one" and "the big calendar hmm no my own one". Mid-clause
    /// it never counts: "we need no pricing page" is ordinary speech.
    public var clauseNo: Bool

    public init(phrases: [String], clauseNo: Bool) {
        self.phrases = phrases
        self.clauseNo = clauseNo
    }

    /// Words that, right after a clause-initial "no", make it the correction
    /// ("no the black one", "no not coffee", "no forget it").
    static let correctionFollowers: Set<String> = [
        "the", "not", "wait", "forget", "actually", "i", "make", "say", "it", "that", "sorry", "scratch",
    ]
    /// "No one reads the FAQ" is a sentence, not a correction.
    static let idiomFollowers: Set<String> = [
        "one", "problem", "matter", "longer", "idea", "way", "doubt", "thanks", "worries", "need", "more",
    ]

    /// The cue that excuses the deleted run `run` of `tokens`, if any. A
    /// correction always retracts something *earlier*, so (PR #65 review):
    /// - a cue inside the run counts only when something before it was
    ///   dropped or changed: a non-filler deleted word earlier in the run,
    ///   or `changedBefore` (Smooth substituted, inserted or deleted a word
    ///   within the `cueWindowWords` words before the run: "thirty seconds,
    ///   actually make it sixty" → "60 seconds"). "Ship it Monday. Actually,
    ///   I'm not sure we need the pricing page." with the second sentence
    ///   dropped isn't excused: everything before the cue was kept;
    /// - a cue after the run (within `cueWindowWords`) counts when it's a
    ///   multi-word cue at a clause boundary, or a single word with its own
    ///   comma ("…the release branch sorry, the"). A sentence start alone
    ///   isn't enough: "Wait until legal replies" is content.
    func cue(in tokens: [WordDiff.Token], run: ClosedRange<Int>, changedBefore: Bool) -> String? {
        guard !tokens.isEmpty else { return nil }
        let lower = max(run.lowerBound, 0)
        let upper = min(run.upperBound + SmoothCheck.cueWindowWords, tokens.count - 1)
        guard lower <= upper else { return nil }
        let keys = tokens.map(\.key)
        let keyed = phrases.map { WordDiff.tokens($0).map(\.key) }
        for start in lower...upper {
            let inRun = start <= run.upperBound
            if inRun {
                let retractsSomething =
                    changedBefore
                    || tokens[run.lowerBound..<start].contains { !TextCleanup.fillerWords.contains($0.key) }
                guard retractsSomething else { continue }
            }
            for (index, cue) in keyed.enumerated() where !cue.isEmpty && start + cue.count <= keys.count {
                guard Array(keys[start..<(start + cue.count)]) == cue else { continue }
                let ownComma = Self.endsWithComma(tokens[start + cue.count - 1])
                let boundary = Self.startsClause(tokens, at: start)
                let counts = inRun || cue.count > 1 ? (boundary || ownComma) : ownComma
                if counts { return phrases[index] }
            }
            if clauseNo, Self.isCorrectionNo(tokens, at: start) {
                return Self.clauseNoLabel
            }
        }
        return nil
    }

    /// Whether the word at `index` starts the text, follows a comma or a
    /// sentence end (closing quotes and brackets ignored), or follows a
    /// filler ("hmm no", "um, no").
    static func startsClause(_ tokens: [WordDiff.Token], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = tokens[index - 1]
        if TextCleanup.fillerWords.contains(previous.key) { return true }
        guard let last = trimmedClosers(previous.display).last else { return false }
        return [",", ".", "!", "?", "…", ";", ":"].contains(last)
    }

    static func endsWithComma(_ token: WordDiff.Token) -> Bool {
        trimmedClosers(token.display).hasSuffix(",")
    }

    /// A clause-initial "no" with a correction's shape: "no," or "no." on
    /// its own, "no" after a filler, or "no" followed by a word that starts
    /// the replacement. Never "no one", "no problem", "no longer"...
    static func isCorrectionNo(_ tokens: [WordDiff.Token], at index: Int) -> Bool {
        guard tokens[index].key == "no", startsClause(tokens, at: index) else { return false }
        let ownPunctuation = trimmedClosers(tokens[index].display).last.map { [",", ".", "!", ";"].contains($0) } ?? false
        if ownPunctuation { return true }
        let next = index + 1 < tokens.count ? tokens[index + 1].key : nil
        if let next, idiomFollowers.contains(next) { return false }
        if index > 0, TextCleanup.fillerWords.contains(tokens[index - 1].key) { return true }
        if let next, correctionFollowers.contains(next) { return true }
        return false
    }

    private static func trimmedClosers(_ display: String) -> String {
        display.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]"))
    }
}

/// The instant, text-only Smooth check for a flagged dictation (FR-6.4,
/// TECH-DESIGN §5.8): did Smooth drop words the speaker meant to keep?
///
/// It aligns the raw transcript R (reference) with the delivered output O
/// (hypothesis) and looks at each run of consecutive deleted words. A run
/// with 4 or more words that aren't fillers is a Smooth drop unless a
/// `SelfCorrectionCues` cue starts inside it or within 12 words after it in
/// R, at a clause boundary: that marks a correction the speaker made and
/// Smooth resolved. (§5.8 says "followed by"; a cue inside the run is
/// counted too, because the correction phrase is usually deleted along with
/// what it retracts: "eh never mind, that's overkill".) Needs no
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
        var runChangedBefore = false
        // R index of the latest substituted, inserted or deleted word.
        var lastChange: Int?
        func closeRun() {
            defer { runStart = nil }
            guard let start = runStart, refIndex > start else { return }
            let range = start...(refIndex - 1)
            let words = rawTokens[range].filter { !TextCleanup.fillerWords.contains($0.key) }
            guard words.count >= minimumRunWords else { return }
            let cue = cues.cue(in: rawTokens, run: range, changedBefore: runChangedBefore)
            let text = rawTokens[range].map(\.display).joined(separator: " ")
            runs.append(Run(wordRange: range, text: text, cue: cue))
        }
        for op in ops {
            switch op {
            case .delete:
                if runStart == nil {
                    runStart = refIndex
                    runChangedBefore = lastChange.map { refIndex - $0 <= cueWindowWords } ?? false
                }
                lastChange = refIndex
                refIndex += 1
            case .same:
                closeRun()
                refIndex += 1
            case .substitute:
                closeRun()
                lastChange = refIndex
                refIndex += 1
            case .insert:
                closeRun()
                lastChange = refIndex
            }
        }
        closeRun()
        return Result(runs: runs)
    }
}
