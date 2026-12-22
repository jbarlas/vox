import Foundation

/// The high-level categories Insights groups sessions into. A short,
/// user-editable list (`insights.categories`) that always ends with "Other".
/// The LLM picks one per session from the list in its prompt; the specific
/// free-form topic is kept as a detail tag under it.
///
/// A stored category that is no longer in the list (it was renamed or
/// removed) is not lost: the session falls back to `classify`, a keyword
/// match over the stored topic and summary, so editing the list re-sorts
/// every session immediately without re-reading any transcript.
public enum InsightsCategories {
    public static let other = "Other"
    public static let maxCount = 12
    public static let maxNameLength = 32

    public static let defaultList = [
        "Coding & tools",
        "Email & messages",
        "Planning & tasks",
        "Docs & writing",
        "Meetings & notes",
        "Research",
        "Property & business",
        "Personal",
        other,
    ]

    /// Trims, drops blanks and case-insensitive duplicates, caps the length
    /// and count, and makes sure "Other" is present, last.
    public static func normalize(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for name in names {
            var trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            if trimmed.count > maxNameLength { trimmed = String(trimmed.prefix(maxNameLength)) }
            let key = trimmed.lowercased()
            guard !trimmed.isEmpty, key != other.lowercased(), seen.insert(key).inserted else { continue }
            result.append(trimmed)
        }
        return Array(result.prefix(maxCount - 1)) + [other]
    }

    /// The list entry `raw` names, tolerating case, "and" for "&", stray
    /// punctuation and a reply that adds words around it. `nil` if none.
    public static func match(_ raw: String, in list: [String]) -> String? {
        let wanted = nameWords(raw)
        guard !wanted.isEmpty else { return nil }
        if let exact = list.first(where: { nameWords($0) == wanted }) { return exact }
        // Whole words only: "category: email & messages" contains the name's
        // words in order, and "Coding" is the start of "Coding & tools".
        // "personality" never matches "Personal", nor "party" "Art".
        let candidates = list.filter { name in
            let candidate = nameWords(name)
            return contains(wanted, run: candidate) || candidate.starts(with: wanted)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private static func nameWords(_ text: String) -> [String] {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "/", with: " and ")
        return lowered.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty && $0 != "and" }
    }

    private static func contains(_ haystack: [String], run needle: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { Array(haystack[$0..<($0 + needle.count)]) == needle }
    }

    /// The spot-check mark that counts toward the model's category accuracy,
    /// if any. A mark counts while the session is still in the category it
    /// judged. Moving a session by hand records a ✗ on the model's category,
    /// and that ✗ keeps counting after the move. A mark on a category the
    /// user chose never counts: it says nothing about the model.
    public static func countedVerdict(_ record: AnalysisRecord, effective: String?) -> Bool? {
        guard let verdict = record.categoryVerdict else { return nil }
        if record.categorySource == .user {
            guard verdict == false, let judged = record.categoryJudged, judged != effective else { return nil }
            return false
        }
        if let judged = record.categoryJudged, judged != effective { return nil }
        return verdict
    }

    // MARK: Rule-based fallback

    /// Keywords for the default categories (matched as whole words, or word
    /// prefixes for stems ending in "*").
    static let keywords: [String: [String]] = [
        "Coding & tools": [
            "code", "coding", "bug*", "build", "compile*", "swift", "python", "javascript", "typescript", "rust",
            "git", "rebase", "merge", "commit*", "branch*", "terminal", "command*", "shell", "script*", "deploy*",
            "api", "function*", "test*", "debug*", "error*", "refactor*", "pull request", "pr", "review comment",
            "code review", "repo*", "xcode", "server*", "database", "sql", "docker", "kubernetes", "cli", "llm",
            "model config", "endpoint", "regex", "css", "html",
        ],
        "Email & messages": [
            "email*", "e-mail", "mail", "message*", "reply", "replies", "slack", "text", "texts", "chat",
            "dm", "inbox", "thank*", "note to", "respond*", "whatsapp", "imessage",
        ],
        "Planning & tasks": [
            "plan", "plans", "planning", "todo", "to-do", "task*", "priorit*", "schedul*", "deadline*", "agenda",
            "roadmap", "goal*", "checklist", "remind*", "errand*", "week plan", "weekly plan",
        ],
        "Docs & writing": [
            "doc", "docs", "document*", "writ*", "draft*", "readme", "blog", "article*", "essay*", "post",
            "outline*", "copy", "spec", "proposal*", "report*", "wiki",
        ],
        "Meetings & notes": [
            "meeting*", "standup", "stand-up", "notes", "minutes", "call notes", "retro*", "sync", "one-on-one",
            "1:1", "interview*", "summary of", "decisions",
        ],
        "Research": [
            "research*", "compar*", "evaluat*", "benchmark*", "investigat*", "study", "studies", "analysis",
            "analys*", "look into", "explor*", "options", "pros and cons",
        ],
        "Property & business": [
            "property", "properties", "rental*", "tenant*", "landlord*", "lease*", "mortgage*", "invoice*",
            "client*", "customer*", "sales", "contract*", "business", "budget*", "tax", "taxes", "accounting",
            "payment*", "quote*", "listing*", "flat", "apartment*", "house",
        ],
        "Personal": [
            "dinner", "lunch", "family", "friend*", "birthday", "holiday*", "vacation", "trip", "travel*",
            "doctor", "dentist", "health", "gym", "workout", "grocer*", "shopping", "kids", "weekend", "personal",
        ],
    ]

    /// A category for an already analysed session from its stored topic and
    /// summary only: the first list entry whose keywords (or, for a custom
    /// entry, whose own words) appear, scored by number of hits, topic words
    /// counting double. "Other" when nothing matches.
    public static func classify(topic: String?, summary: String?, in list: [String]) -> String {
        let topicWords = Text(words(topic ?? ""))
        let summaryWords = Text(words(summary ?? ""))
        var best: (name: String, score: Int)?
        for name in list where name != other {
            let terms = keywords[name] ?? customTerms(for: name)
            var score = 0
            for term in terms {
                if topicWords.hits(term) { score += 2 }
                if summaryWords.hits(term) { score += 1 }
            }
            if score > 0, score > (best?.score ?? 0) { best = (name, score) }
        }
        return best?.name ?? other
    }

    /// For a category the user added or renamed: its own words of 3+
    /// letters, as stems, plus the keywords of any default category it
    /// shares a word with ("Messages" keeps "Email & messages"' keywords).
    private static func customTerms(for name: String) -> [String] {
        let own = words(name).filter { $0.count >= 3 && $0 != "and" }
        var terms = own.map { word in word.count > 4 ? String(word.prefix(word.count - 1)) + "*" : word }
        for (defaultName, defaultTerms) in keywords {
            let shared = Set(words(defaultName).filter { $0.count >= 4 }).intersection(own)
            if !shared.isEmpty { terms += defaultTerms }
        }
        return terms
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-:")).inverted)
            .filter { !$0.isEmpty }
    }

    /// A topic or summary prepared once for every keyword test.
    private struct Text {
        let words: [String]
        let set: Set<String>
        let joined: String

        init(_ words: [String]) {
            self.words = words
            set = Set(words)
            joined = " " + words.joined(separator: " ") + " "
        }

        func hits(_ term: String) -> Bool {
            if words.isEmpty { return false }
            if term.hasSuffix("*") {
                let stem = term.dropLast()
                return words.contains { $0.hasPrefix(stem) }
            }
            if term.contains(" ") { return joined.contains(" \(term) ") }
            return set.contains(term)
        }
    }

    /// The category a session counts under with the current list: its
    /// stored category when the list still has it, otherwise the keyword
    /// fallback over its topic and summary.
    /// One aggregation pass's classifier: topics repeat, so each distinct
    /// topic + summary is classified once.
    final class Memo {
        let list: [String]
        private var cache: [String: String] = [:]

        init(list: [String]) { self.list = list }

        func classify(topic: String?, summary: String?) -> String {
            let key = (topic ?? "") + "\u{1}" + (summary ?? "")
            if let hit = cache[key] { return hit }
            let result = InsightsCategories.classify(topic: topic, summary: summary, in: list)
            cache[key] = result
            return result
        }

        func effective(_ record: AnalysisRecord) -> String? {
            guard record.status == .analyzed else { return nil }
            if let stored = record.category, let current = match(stored, in: list) { return current }
            return classify(topic: record.topic, summary: record.summary)
        }
    }

    public static func effective(_ record: AnalysisRecord, in list: [String]) -> String? {
        guard record.status == .analyzed else { return nil }
        if let stored = record.category, let current = match(stored, in: list) { return current }
        return classify(topic: record.topic, summary: record.summary, in: list)
    }
}
