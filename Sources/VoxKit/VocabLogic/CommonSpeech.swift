import Foundation

/// Whether a heard phrase is ordinary English (TECH-DESIGN §5.4): every word
/// is among the 20,000 most common in `ReferenceWordFrequencies`. Vox only
/// ever *replaces* a heard phrase that isn't ordinary: "light switch", "tide
/// water" and "cube control" are things people say and mean, so rules for
/// them default to Hint; "Zefferin" isn't, so replacing it can't damage a
/// real sentence.
///
/// Word frequency only; it never tries to detect names, and it is never
/// learned or adjusted by calibration.
public enum CommonSpeech {
    /// How many of the reference table's top-ranked words count as ordinary.
    public static let ordinaryRank = 20_000

    /// The top `ordinaryRank` reference words, lowercased. The table lists
    /// words most frequent first.
    static let ordinaryWords: Set<String> = {
        var result = Set<String>()
        result.reserveCapacity(ordinaryRank)
        for line in ReferenceWordFrequencies.table.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let space = line.firstIndex(of: " ") else { continue }
            result.insert(String(line[..<space]))
            if result.count == ordinaryRank { break }
        }
        return result
    }()

    /// True when every word of `heard` is ordinary. Safe by default: an
    /// empty phrase is ordinary (nothing to replace), numbers are ordinary,
    /// and an inflection counts when its headword does ("switches",
    /// "don't"), since the table lists headwords only.
    ///
    /// A curly apostrophe reads as a straight one ("isn’t"), and a hyphenated
    /// word is ordinary when it is ordinary joined or when every part is
    /// ("light-switch", "follow-up"): whisper.cpp writes both forms.
    public static func isOrdinary(_ heard: String) -> Bool {
        let straight = heard.replacingOccurrences(of: "\u{2019}", with: "'")
        return WordDiff.tokens(straight).allSatisfy { token in
            if isOrdinaryWord(token.key) { return true }
            let parts = token.display.split(whereSeparator: { $0 == "-" || $0 == "\u{2010}" || $0 == "\u{2013}" })
            let keys = parts.compactMap { WordDiff.tokens(String($0)).first?.key }
            return keys.count > 1 && keys.allSatisfy(isOrdinaryWord)
        }
    }

    static func isOrdinaryWord(_ word: String) -> Bool {
        if word.allSatisfy(\.isNumber) { return true }
        let bare = TermCounter.droppingPossessive(word)
        for candidate in [word, bare] {
            if ordinaryWords.contains(candidate) { return true }
            if ReferenceWordFrequencies.baseForms(of: candidate).contains(where: ordinaryWords.contains) {
                return true
            }
        }
        return false
    }
}
