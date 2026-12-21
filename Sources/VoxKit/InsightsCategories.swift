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
        let wanted = key(raw)
        guard !wanted.isEmpty else { return nil }
        if let exact = list.first(where: { key($0) == wanted }) { return exact }
        // "Coding" for "Coding & tools", or "category: email & messages".
        let candidates = list.filter { name in
            let nameKey = key(name)
            return wanted.contains(nameKey) || nameKey.hasPrefix(wanted + " ") || nameKey.split(separator: " ").first.map { String($0) == wanted } == true
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private static func key(_ text: String) -> String {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "/", with: " and ")
        let words = lowered.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty && $0 != "and" }
        return words.joined(separator: " ")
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
        let topicWords = words(topic ?? "")
        let summaryWords = words(summary ?? "")
        let topicText = " " + topicWords.joined(separator: " ") + " "
        let summaryText = " " + summaryWords.joined(separator: " ") + " "
        var best: (name: String, score: Int)?
        for name in list where name != other {
            let terms = keywords[name] ?? customTerms(for: name)
            var score = 0
            for term in terms {
                if hits(term, words: topicWords, text: topicText) { score += 2 }
                if hits(term, words: summaryWords, text: summaryText) { score += 1 }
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

    private static func hits(_ term: String, words: [String], text: String) -> Bool {
        if term.hasSuffix("*") {
            let stem = String(term.dropLast())
            return words.contains { $0.hasPrefix(stem) }
        }
        if term.contains(" ") { return text.contains(" \(term) ") }
        return words.contains(term)
    }

    /// The category a session counts under with the current list: its
    /// stored category when the list still has it, otherwise the keyword
    /// fallback over its topic and summary.
    public static func effective(_ record: AnalysisRecord, in list: [String]) -> String? {
        guard record.status == .analyzed else { return nil }
        if let stored = record.category, let current = match(stored, in: list) { return current }
        return classify(topic: record.topic, summary: record.summary, in: list)
    }
}
