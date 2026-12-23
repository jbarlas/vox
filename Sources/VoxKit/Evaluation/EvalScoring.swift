import Foundation

/// How one output scores against its ideal. Rule checks are kept apart
/// from the similarity number on purpose: one blended score would let a
/// fluent rewrite hide a dropped clause.
public struct EvalScore: Codable, Sendable, Equatable {
    /// 1 − word error rate against the ideal, after `BacktrackingSuite`'s
    /// normalization (so "3:30" and "three thirty" match). 0...1.
    public var similarity: Double
    /// `ModeOutputCheck` failed (summary): too short, too long, or it
    /// answered instead of editing.
    public var guardFailure: String?
    /// Runs of the ideal's words (3 or more that aren't filler) the output
    /// left out: content the mode dropped.
    public var lostContent: [String]
    /// Runs the ideal removed from what was said (2 or more non-filler
    /// words) that the output kept: a correction or false start the mode
    /// didn't resolve.
    public var keptRetractions: [String]
    /// Numbers, names, paths, URLs and code tokens in the ideal that the
    /// output lost or respelled.
    public var lostEntities: [String]
    /// Vocabulary terms in the ideal the output didn't spell that way.
    public var lostTerms: [String]
    /// Filler words left in that the ideal doesn't have (minor).
    public var fillersLeft: Int

    public init(
        similarity: Double, guardFailure: String? = nil, lostContent: [String] = [], keptRetractions: [String] = [],
        lostEntities: [String] = [], lostTerms: [String] = [], fillersLeft: Int = 0
    ) {
        self.similarity = similarity
        self.guardFailure = guardFailure
        self.lostContent = lostContent
        self.keptRetractions = keptRetractions
        self.lostEntities = lostEntities
        self.lostTerms = lostTerms
        self.fillersLeft = fillersLeft
    }

    /// Rule failures, each counted once: what "errors" means everywhere.
    public var errorCount: Int {
        (guardFailure == nil ? 0 : 1) + lostContent.count + keptRetractions.count + lostEntities.count + lostTerms.count
    }

    /// One line per problem, for the report.
    public var notes: [String] {
        var notes: [String] = []
        if let guardFailure { notes.append("guard: \(guardFailure)") }
        notes += lostContent.map { "dropped “\($0)”" }
        notes += keptRetractions.map { "kept “\($0)”, which you took back" }
        notes += lostEntities.map { "lost \($0)" }
        notes += lostTerms.map { "misspelled \($0)" }
        if fillersLeft > 0 { notes.append("\(fillersLeft) filler\(fillersLeft == 1 ? "" : "s") left") }
        return notes
    }
}

public enum EvalScoring {
    /// Words that are filler wherever they appear. Ambiguous ones ("like",
    /// "so", "just") are left out: only the ideal can say whether they were
    /// filler, and similarity already counts them.
    static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "hmm", "mm", "ah"]

    public static func score(
        raw: String, output: String, ideal: String, outputGuard: ModeOutputGuard? = .default, vocabulary: [String] = []
    ) -> EvalScore {
        let normalizedIdeal = BacktrackingSuite.normalize(ideal)
        let normalizedOutput = BacktrackingSuite.normalize(output)
        let wer = WordDiff.score(reference: normalizedIdeal, hypothesis: normalizedOutput).wer
        var score = EvalScore(similarity: max(0, min(1, 1 - wer)))
        if let outputGuard {
            let check = ModeOutputCheck.evaluate(raw: raw, output: output, guard: outputGuard)
            if !check.isOK { score.guardFailure = check.summary }
        }
        score.lostContent = deletedRuns(reference: ideal, hypothesis: output, minimumWords: 3)
        score.keptRetractions = keptRetractions(raw: raw, ideal: ideal, output: output)
        score.lostEntities = lostEntities(ideal: ideal, output: output)
        score.lostTerms = lostTerms(ideal: ideal, output: output, vocabulary: vocabulary)
        let idealFillers = fillerCount(ideal)
        score.fillersLeft = max(0, fillerCount(output) - idealFillers)
        return score
    }

    /// Runs of `reference` words missing from `hypothesis`, with at least
    /// `minimumWords` words that aren't filler, as written in `reference`.
    static func deletedRuns(reference: String, hypothesis: String, minimumWords: Int) -> [String] {
        let ref = WordDiff.words(reference)
        let hyp = WordDiff.words(hypothesis)
        let ops = WordDiff.alignIndexed(reference: ref, hypothesis: hyp)
        var runs: [[Int]] = []
        var current: [Int] = []
        for op in ops {
            switch op {
            case .delete(let r):
                current.append(r)
            case .insert:
                continue
            case .same, .substitute:
                if !current.isEmpty { runs.append(current); current = [] }
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs.compactMap { run in
            let content = run.filter { !fillers.contains(ref[$0].key) }
            guard content.count >= minimumWords else { return nil }
            return run.map { ref[$0].display }.joined(separator: " ")
                .trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        }
    }

    /// What the speaker took back: runs the ideal removed from the raw
    /// transcript. One the output still contains (as consecutive words) is
    /// a correction the mode didn't resolve.
    static func keptRetractions(raw: String, ideal: String, output: String) -> [String] {
        let removed = deletedRuns(reference: raw, hypothesis: ideal, minimumWords: 2)
        let outputKeys = WordDiff.words(output).map(\.key)
        let idealKeys = WordDiff.words(ideal).map(\.key)
        return removed.filter { phrase in
            let keys = WordDiff.words(phrase).map(\.key).filter { !fillers.contains($0) }
            guard keys.count >= 2 else { return false }
            // Words the ideal keeps elsewhere ("the status") prove nothing.
            return contains(outputKeys, keys) && !contains(idealKeys, keys)
        }
    }

    static func contains(_ haystack: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        for start in 0...(haystack.count - needle.count) where Array(haystack[start..<start + needle.count]) == needle {
            return true
        }
        return false
    }

    /// Tokens worth keeping exactly: anything with a digit, a path, URL,
    /// handle or code-ish token, and capitalized words that don't start a
    /// sentence (names). Numbers compare normalized ("4:30" = "four thirty");
    /// the rest compare case-sensitively, so a respelled name counts.
    static func lostEntities(ideal: String, output: String) -> [String] {
        let words = WordDiff.words(ideal)
        let outputDisplays = Set(WordDiff.words(output).map { strip($0.display) })
        // `normalize` pads with one space each side.
        let normalizedOutput = BacktrackingSuite.normalize(output)
        var lost: [String] = []
        var previousEndsSentence = true
        for word in words {
            let token = strip(word.display)
            defer { previousEndsSentence = word.display.last.map { ".!?:".contains($0) } ?? false }
            guard !token.isEmpty else { continue }
            let hasDigit = token.contains { $0.isNumber }
            let codeLike = token.contains { "/_@.:#=".contains($0) } && token.count > 2
            let name = !previousEndsSentence && token.first?.isUppercase == true && token != "I" && !token.hasPrefix("I'")
            guard hasDigit || codeLike || name else { continue }
            let found: Bool
            if hasDigit {
                let normalized = BacktrackingSuite.normalize(token).trimmingCharacters(in: .whitespaces)
                found = normalized.isEmpty || normalizedOutput.contains(" " + normalized + " ") || outputDisplays.contains(token)
            } else {
                found = outputDisplays.contains(token)
            }
            if !found, !lost.contains(token) { lost.append(token) }
        }
        return lost
    }

    static func lostTerms(ideal: String, output: String, vocabulary: [String]) -> [String] {
        vocabulary.filter { term in
            let trimmed = term.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, ideal.range(of: trimmed, options: [.caseInsensitive]) != nil else { return false }
            // The ideal's own spelling is the one that counts.
            return output.range(of: trimmed) == nil
        }
    }

    static func fillerCount(_ text: String) -> Int {
        WordDiff.words(text).filter { fillers.contains($0.key) }.count
    }

    /// Trailing and leading punctuation off a token ("grafana/vox-prod." →
    /// "grafana/vox-prod").
    static func strip(_ token: String) -> String {
        token.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?\"“”'‘’()[]{}"))
    }
}
