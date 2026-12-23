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
    ///   dropped or changed: a deleted word earlier in the run that isn't a
    ///   filler or part of a tidy edit (`tidy`, R word indices),
    ///   or `changedBefore` (Smooth really changed a word within
    ///   `SmoothCheck.changeWindowWords` before the run: "thirty seconds,
    ///   actually make it sixty" → "60 seconds"; tidy edits such as filler
    ///   deletion or "third" → "3rd" don't count). "Ship it Monday.
    ///   Actually, I'm not sure we need the pricing page." with the second
    ///   sentence dropped isn't excused: nothing before the cue was changed;
    /// - a cue after the run (within `cueWindowWords`) counts when it's a
    ///   multi-word cue at a clause boundary, or a single word with its own
    ///   comma ("…the release branch sorry, the"). A sentence start alone
    ///   isn't enough: "Wait until legal replies" is content.
    func cue(
        in tokens: [WordDiff.Token], run: ClosedRange<Int>, changedBefore: Bool, tidy: Set<Int> = []
    ) -> String? {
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
                    || (run.lowerBound..<start).contains { index in
                        !tidy.contains(index) && !TextCleanup.fillerWords.contains(tokens[index].key)
                    }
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

    /// How far before a run a real change may be for a cue opening the run
    /// to count. The window also stops at the start of the run's sentence in
    /// R: a correction retracts something in its own sentence. 3 words (the
    /// review's suggestion) is too tight for message-4, "tell Alex the slides
    /// look great, oh actually tell Jordan", where "Alex" is 5 words back.
    public static let changeWindowWords = 12

    public static func check(
        raw: String, output: String, cues: SelfCorrectionCues = .standard
    ) -> Result {
        let rawTokens = WordDiff.tokens(raw)
        let ops = WordDiff.align(reference: raw, hypothesis: output)
        let changes = realChanges(ops: ops, rawTokens: rawTokens)
        // Deleted R words that are only tidying ("fifty" in "nineteen fifty" → "$1,950").
        let realOps = Set(changes.map(\.opIndex))
        var tidyDeleted = Set<Int>()
        var wordIndex = 0
        for (opIndex, op) in ops.enumerated() {
            switch op {
            case .delete:
                if !realOps.contains(opIndex) { tidyDeleted.insert(wordIndex) }
                wordIndex += 1
            case .same, .substitute: wordIndex += 1
            case .insert: break
            }
        }

        var runs: [Run] = []
        var refIndex = 0
        var runStart: Int?
        var runChangedBefore = false
        func closeRun() {
            defer { runStart = nil }
            guard let start = runStart, refIndex > start else { return }
            let range = start...(refIndex - 1)
            let words = rawTokens[range].filter { !TextCleanup.fillerWords.contains($0.key) }
            guard words.count >= minimumRunWords else { return }
            let cue = cues.cue(in: rawTokens, run: range, changedBefore: runChangedBefore, tidy: tidyDeleted)
            let text = rawTokens[range].map(\.display).joined(separator: " ")
            runs.append(Run(wordRange: range, text: text, cue: cue))
        }
        for (opIndex, op) in ops.enumerated() {
            switch op {
            case .delete:
                if runStart == nil {
                    runStart = refIndex
                    let sentenceStart = sentenceStart(rawTokens, before: refIndex)
                    runChangedBefore = changes.contains { change in
                        change.opIndex < opIndex && change.refIndex >= sentenceStart
                            && refIndex - change.refIndex <= changeWindowWords
                    }
                }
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

    /// The R index of the first word of the sentence containing `index`.
    static func sentenceStart(_ tokens: [WordDiff.Token], before index: Int) -> Int {
        var start = index
        while start > 0 {
            let previous = tokens[start - 1].display.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]"))
            if let last = previous.last, ".!?…".contains(last) { break }
            start -= 1
        }
        return start
    }

    // MARK: Tidy edits

    /// A change Smooth made that isn't tidying: its op index, and the R word
    /// index it sits at (for an insertion, the next R word's index).
    struct Change: Equatable {
        var opIndex: Int
        var refIndex: Int
    }

    /// Single words whose deletion is tidying: fillers, plus the one-word
    /// contextual fillers `TextCleanup` removes ("So, …", "…, like, …") and
    /// "oh".
    static let tidyDeletions: Set<String> = TextCleanup.fillerWords.union(["so", "like", "okay", "alright", "oh"])
    /// Two-word contextual fillers: deleting either word is tidying.
    static let tidyPairs: Set<[String]> = [["you", "know"], ["i", "mean"], ["kind", "of"], ["sort", "of"]]

    /// The ops that changed what was said, skipping tidy edits: filler
    /// deletions, case and punctuation (already equal to `WordDiff`), number
    /// formatting ("third" → "3rd", "nineteen fifty" → "$1,950", compared
    /// with `BacktrackingSuite.normalize`) and contractions ("do not" →
    /// "don't").
    static func realChanges(ops: [WordDiff.Op], rawTokens: [WordDiff.Token]) -> [Change] {
        // R index of each op (insertions take the next R word's).
        var refIndices: [Int] = []
        var refIndex = 0
        for op in ops {
            refIndices.append(refIndex)
            if case .insert = op { continue }
            refIndex += 1
        }
        var tidy = Set<Int>()
        for (index, op) in ops.enumerated() {
            switch op {
            case .delete:
                let at = refIndices[index]
                if isTidyDeletion(rawTokens, at: at) { tidy.insert(index) }
            case .substitute(let old, let new):
                if let span = tidySpan(ops: ops, substitutionAt: index, old: old, new: new) { tidy.formUnion(span) }
            case .same, .insert:
                break
            }
        }
        return ops.indices.compactMap { index in
            switch ops[index] {
            case .same: return nil
            default: return tidy.contains(index) ? nil : Change(opIndex: index, refIndex: refIndices[index])
            }
        }
    }

    static func isTidyDeletion(_ tokens: [WordDiff.Token], at index: Int) -> Bool {
        let key = tokens[index].key
        if tidyDeletions.contains(key) { return true }
        if index + 1 < tokens.count, tidyPairs.contains([key, tokens[index + 1].key]) { return true }
        if index > 0, tidyPairs.contains([tokens[index - 1].key, key]) { return true }
        return false
    }

    /// The op indices of a tidy edit around the substitution at `index`:
    /// the substitution alone when the two forms normalize equal, or with up
    /// to 3 adjacent deletions when together they do ("nineteen fifty" →
    /// "1,950") or the new word contracts them ("do not" → "don't").
    static func tidySpan(ops: [WordDiff.Op], substitutionAt index: Int, old: String, new: String) -> Set<Int>? {
        let target = tidyForm(expandingContractions(new))
        func deletedWord(_ at: Int) -> String? {
            guard ops.indices.contains(at), case .delete(let word) = ops[at] else { return nil }
            return word
        }
        var before: [Int] = []
        while before.count < 3, deletedWord(index - before.count - 1) != nil { before.insert(index - before.count - 1, at: 0) }
        var after: [Int] = []
        while after.count < 3, deletedWord(index + after.count + 1) != nil { after.append(index + after.count + 1) }
        for lead in 0...before.count {
            for trail in 0...after.count {
                let span = Array(before.suffix(lead)) + [index] + Array(after.prefix(trail))
                let words = span.map { $0 == index ? old : deletedWord($0)! }
                if tidyForm(words.joined(separator: " ")) == target { return Set(span) }
            }
        }
        return nil
    }

    /// `BacktrackingSuite.normalize`, with adjacent numbers joined, so a
    /// spoken "nineteen fifty" ("19 50") matches "$1,950" ("1950").
    static func tidyForm(_ text: String) -> String {
        BacktrackingSuite.normalize(text).replacingOccurrences(
            of: #"(?<=\d) (?=\d)"#, with: "", options: .regularExpression)
    }

    /// "don't" → "do not", "it's" → "it is", "won't" → "will not".
    static func expandingContractions(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let irregular = ["won't": "will not", "can't": "can not", "shan't": "shall not", "ain't": "is not"]
        let bare = lowered.trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "'")))
        if let expansion = irregular[bare] { return expansion }
        let suffixes = [("n't", " not"), ("'re", " are"), ("'ll", " will"), ("'ve", " have"), ("'m", " am"),
                        ("'s", " is"), ("'d", " would")]
        for (suffix, expansion) in suffixes where bare.hasSuffix(suffix) {
            return String(bare.dropLast(suffix.count)) + expansion
        }
        return text
    }
}
