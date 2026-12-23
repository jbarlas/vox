import Foundation

/// The vocabulary an LLM mode's request carries, kept small and private.
///
/// - Hand-added terms (`config.vocabulary`) always go: the user typed them
///   for this purpose.
/// - Terms seeded from the user's notes go only to an endpoint on this Mac,
///   unless the user opted in to sending them to a remote one
///   (`vocab.send_seeded_to_remote_llm`). They are mined from private
///   writing (names, project codenames). "On this Mac" means a loopback
///   endpoint; a local proxy that forwards to a hosted model still sends
///   them on, which the UI and README say.
/// - Seeded terms are included only when the transcript has something that
///   sounds like them (a near-spelling, or the term split into words, e.g.
///   "light switch" for "Lightswitch"), best matches first. A term already
///   spelled right needs no help.
/// - The list is capped (`maxSeeded` terms, `maxCharacters` in all, user
///   terms first), so a small local model isn't handed hundreds of
///   irrelevant terms on every dictation.
public enum LLMGlossary {
    public static let maxCharacters = 400
    public static let maxSeeded = 12

    public static func terms(
        for transcript: String,
        vocabulary: [VocabularyEntry],
        includeSeeded: Bool
    ) -> [String] {
        let user = VocabInjector.normalize(vocabulary.filter { $0.source == .user }.map(\.term))
        var chosen: [String] = []
        var length = 0
        func add(_ term: String) -> Bool {
            let extra = term.count + (chosen.isEmpty ? 0 : 2)
            guard length + extra <= maxCharacters else { return false }
            chosen.append(term)
            length += extra
            return true
        }
        for term in user where !add(term) { break }
        guard includeSeeded else { return chosen }

        let taken = Set(chosen.map { $0.lowercased() })
        let words = FoldedWords(transcript)
        let seeded = vocabulary.filter { $0.source == .corpus && !taken.contains($0.term.lowercased()) }
        let ranked = seeded.compactMap { entry -> (VocabularyEntry, Int)? in
            guard let found = match(FoldedTerm(entry.term), in: words) else { return nil }
            return (entry, found.distance)
        }
        .sorted { a, b in
            a.1 != b.1 ? a.1 < b.1 : (a.0.score ?? 0) > (b.0.score ?? 0)
        }
        var count = 0
        for (entry, _) in ranked where count < maxSeeded {
            if add(entry.term) { count += 1 }
        }
        return chosen
    }

    /// Where a term sounds present in a transcript.
    public struct Match: Sendable, Equatable {
        /// 0 for the same letters (different case, or split into words);
        /// more for a near-spelling.
        public let distance: Int
        /// The matched words: indices into `WordDiff.words(transcript)`.
        /// Up to 3 words, joined ("light switch" for "Lightswitch").
        public let wordRange: Range<Int>

        public init(distance: Int, wordRange: Range<Int>) {
            self.distance = distance
            self.wordRange = wordRange
        }
    }

    /// A transcript's words with their match keys computed once, so many
    /// terms can be matched against them without re-folding every word.
    ///
    /// Matching runs over *parts*: each `WordDiff` word split on anything
    /// but letters, digits, `'`, `-` and `.`, so a name next to a slash or a
    /// dash ("Zefferin/Tom", "Zefferin—today") is still found. A match maps
    /// back to the enclosing words for `wordRange`.
    public struct FoldedWords: Sendable {
        public let words: [WordDiff.Word]
        /// Each part as spelled (for the already-spelled-right check).
        let bare: [String]
        /// Letters and digits, lowercased.
        let keys: [String]
        /// The `words` index each part belongs to.
        let wordIndex: [Int]

        public init(_ words: [WordDiff.Word]) {
            self.words = words
            var bare: [String] = []
            var keys: [String] = []
            var wordIndex: [Int] = []
            for (index, word) in words.enumerated() {
                for part in LLMGlossary.words(word.display) {
                    let key = LLMGlossary.key(part)
                    guard !key.isEmpty else { continue }
                    bare.append(part)
                    keys.append(key)
                    wordIndex.append(index)
                }
            }
            self.bare = bare
            self.keys = keys
            self.wordIndex = wordIndex
        }

        public init(_ transcript: String) {
            self.init(WordDiff.words(transcript))
        }
    }

    /// A term with its match keys computed once.
    public struct FoldedTerm: Sendable {
        public let term: String
        let key: String
        let sound: String
        let words: [String]

        public init(_ term: String) {
            self.term = term
            self.key = LLMGlossary.key(term)
            self.sound = LLMGlossary.sound(key)
            self.words = LLMGlossary.words(term)
        }
    }

    /// A term's words as typed (letters and digits; inner `'`, `-` and
    /// `.` kept), for the exact-spelling check.
    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "-" && $0 != "." })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'-.")) }
            .filter { !$0.isEmpty }
    }

    /// How closely, and where, the transcript sounds like `term`: nil if
    /// not at all, and nil when the term is already there spelled right
    /// (nothing to fix). The best (closest, then earliest) span wins.
    public static func match(_ term: String, in transcript: String) -> Match? {
        match(FoldedTerm(term), in: FoldedWords(transcript))
    }

    public static func match(_ term: FoldedTerm, in folded: FoldedWords) -> Match? {
        let target = term.sound
        guard term.key.count >= 3 else { return nil }
        let termWords = term.words
        let words = folded.bare
        // Already spelled right: nothing to fix.
        if !termWords.isEmpty, termWords.count <= words.count {
            for start in 0...(words.count - termWords.count)
            where Array(words[start..<start + termWords.count]) == termWords {
                return nil
            }
        }
        let allowed = target.count >= 8 ? 2 : target.count >= 5 ? 1 : 0
        var best: Match?
        for start in folded.keys.indices {
            var joined = ""
            for end in start..<min(start + 3, folded.keys.count) {
                joined = sound(joined + folded.keys[end])
                if joined.count > target.count + 2 { break }
                guard abs(joined.count - target.count) <= allowed else { continue }
                let distance = levenshtein(joined, target)
                if distance <= allowed, distance < (best?.distance ?? .max) {
                    best = Match(distance: distance, wordRange: folded.wordIndex[start]..<(folded.wordIndex[end] + 1))
                }
            }
        }
        return best
    }

    static func key(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Folds spellings that sound alike, so "zefirine" is close to
    /// "Zephyrine": ph→f, y→i, ck/c/q→k, doubled letters once.
    static func sound(_ key: String) -> String {
        var s = key.replacingOccurrences(of: "ph", with: "f")
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "q", with: "k")
            .replacingOccurrences(of: "c", with: "k")
            .replacingOccurrences(of: "y", with: "i")
        var out = ""
        for ch in s where ch != out.last { out.append(ch) }
        s = out
        return s
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}
