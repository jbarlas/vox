import Foundation

/// Builds whisper.cpp's `initial_prompt`: the one place that decides what a
/// dictation is biased toward. The dictation pipeline and `Retranscriber`
/// both use it, so a re-transcription of a kept recording with the same
/// config is prompted exactly like the dictation was.
///
/// Order: hand-added terms, then rule hints (capped at
/// `maxRuleCharacters`), then corpus terms, all within
/// `VocabInjector.maxPromptCharacters`. Truncation drops from the end, so
/// hand terms are the last to go.
public enum PromptBuilder {
    /// Rule hints never take more than this much of the prompt.
    public static let maxRuleCharacters = 150

    public struct Prompt: Sendable, Equatable {
        /// The prompt, or nil when there are no terms.
        public let text: String?
        /// The terms that made it into `text` whole, in order.
        public let includedTerms: [String]
        /// How many terms were offered before the length cap.
        public let offeredTerms: Int

        public init(text: String?, includedTerms: [String], offeredTerms: Int) {
            self.text = text
            self.includedTerms = includedTerms
            self.offeredTerms = offeredTerms
        }

        public static let none = Prompt(text: nil, includedTerms: [], offeredTerms: 0)

        /// Whether the cap dropped any term.
        public var isTruncated: Bool { includedTerms.count < offeredTerms }
    }

    public static func build(hand: [String], ruleTerms: [String] = [], corpus: [String] = []) -> Prompt {
        let handTerms = VocabInjector.normalize(hand)
        var seen = Set(handTerms.map { $0.lowercased() })
        var rules: [String] = []
        var ruleLength = 0
        for term in VocabInjector.normalize(ruleTerms) where !seen.contains(term.lowercased()) {
            let extra = term.count + (rules.isEmpty ? 0 : 2)
            guard ruleLength + extra <= maxRuleCharacters else { continue }
            rules.append(term)
            ruleLength += extra
            seen.insert(term.lowercased())
        }
        let ordered = VocabInjector.normalize(handTerms + rules + corpus)
        guard let text = VocabInjector.initialPrompt(vocabulary: ordered) else { return .none }
        return Prompt(text: text, includedTerms: Array(ordered.prefix(includedCount(ordered, in: text))), offeredTerms: ordered.count)
    }

    /// For entries merged by `VocabularyEntry.merge` (hand terms first).
    public static func build(entries: [VocabularyEntry], ruleTerms: [String] = []) -> Prompt {
        build(
            hand: entries.filter { $0.source == .user }.map(\.term),
            ruleTerms: ruleTerms,
            corpus: entries.filter { $0.source == .corpus }.map(\.term)
        )
    }

    /// The vocabulary a dictation with `config` uses: hand terms plus the
    /// cached `corpus.json` (a small JSON read, never an extraction).
    public static func vocabulary(config: VoxConfig, paths: VoxPaths) -> [VocabularyEntry] {
        VocabularyEntry.merge(user: config.vocabulary, corpus: CorpusVocabularyStore(paths: paths).loadForInference())
    }

    /// The prompt a dictation with `config` would use right now.
    public static func dictationPrompt(config: VoxConfig, paths: VoxPaths) -> Prompt {
        build(entries: vocabulary(config: config, paths: paths))
    }

    /// How many of `terms` appear whole in `text` ("Glossary: a, b, c.").
    static func includedCount(_ terms: [String], in text: String) -> Int {
        let prefix = "Glossary: "
        var length = prefix.count + 1  // the closing "."
        var lengths: [Int] = [length]
        for (index, term) in terms.enumerated() {
            length += term.count + (index == 0 ? 0 : 2)
            lengths.append(length)
        }
        let target = text.count
        for k in stride(from: terms.count, through: 1, by: -1) where lengths[k] == target {
            if text == prefix + terms.prefix(k).joined(separator: ", ") + "." { return k }
        }
        return 0
    }
}
