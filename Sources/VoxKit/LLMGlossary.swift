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
        let words = Self.words(transcript)
        let seeded = vocabulary.filter { $0.source == .corpus && !taken.contains($0.term.lowercased()) }
        let ranked = seeded.compactMap { entry -> (VocabularyEntry, Int)? in
            guard let distance = match(entry.term, in: words) else { return nil }
            return (entry, distance)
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

    /// The transcript's words as spoken (letters and digits only), keeping
    /// their original spelling for the exact-match check.
    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "-" && $0 != "." })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'-.")) }
            .filter { !$0.isEmpty }
    }

    /// How closely the transcript sounds like `term`: nil if not at all, 0
    /// for the same letters (different case or split into words), more for
    /// a near-spelling. Nil when the term is already there, spelled right.
    static func match(_ term: String, in words: [String]) -> Int? {
        let target = sound(key(term))
        guard key(term).count >= 3 else { return nil }
        let termWords = Self.words(term)
        // Already spelled right: nothing to fix.
        if termWords.count <= words.count {
            for start in 0...(words.count - termWords.count)
            where Array(words[start..<start + termWords.count]) == termWords {
                return nil
            }
        }
        var best: Int?
        for start in words.indices {
            var joined = ""
            for end in start..<min(start + 3, words.count) {
                joined = sound(joined + key(words[end]))
                if joined.count > target.count + 2 { break }
                let allowed = target.count >= 8 ? 2 : target.count >= 5 ? 1 : 0
                guard abs(joined.count - target.count) <= allowed else { continue }
                let distance = levenshtein(joined, target)
                if distance <= allowed, distance < (best ?? .max) { best = distance }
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
