import Foundation

/// One worked example for an LLM mode, sent as a user turn (the input wrapped
/// in `<transcript>` like a real request) followed by an assistant turn.
public struct ModeExample: Codable, Sendable, Equatable {
    public var input: String
    public var output: String

    public init(input: String, output: String) {
        self.input = input
        self.output = output
    }
}

/// How far an LLM cleanup may move the word count before its output is
/// treated as a failure. A cleanup mode that returns a third of the words, or
/// half again as many, has summarized, answered, or hallucinated — and the
/// user is better served by the raw transcript.
public struct ModeOutputGuard: Codable, Sendable, Equatable {
    /// `false` turns the guard off, for a custom mode that is meant to
    /// rewrite (translate, summarize, expand).
    public var enabled: Bool?
    public var minWordRatio: Double?
    public var maxWordRatio: Double?

    public init(enabled: Bool? = nil, minWordRatio: Double? = nil, maxWordRatio: Double? = nil) {
        self.enabled = enabled
        self.minWordRatio = minWordRatio
        self.maxWordRatio = maxWordRatio
    }

    public static let `default` = ModeOutputGuard(minWordRatio: 0.4, maxWordRatio: 1.2)
    public static let disabled = ModeOutputGuard(enabled: false)

    public var isEnabled: Bool { enabled ?? true }
    public var minRatio: Double { minWordRatio ?? Self.default.minWordRatio! }
    public var maxRatio: Double { maxWordRatio ?? Self.default.maxWordRatio! }

    /// Below this many words a ratio means little ("um yeah okay" → "Yeah."
    /// is a correct 0.33), so only the answer check applies.
    public static let minimumWordsForRatio = 8
}

/// The guard's verdict on one LLM output. Shared by `ModeRunner` (which falls
/// back to the raw transcript) and `vox modes eval` (which flags it).
public enum ModeOutputCheck: Equatable, Sendable {
    case ok
    case tooShort(ratio: Double)
    case tooLong(ratio: Double)
    case looksLikeAnswer(String)

    public var isOK: Bool { self == .ok }

    public var summary: String {
        switch self {
        case .ok: return "ok"
        case .tooShort(let ratio): return String(format: "too short (%.0f%% of the raw words)", ratio * 100)
        case .tooLong(let ratio): return String(format: "too long (%.0f%% of the raw words)", ratio * 100)
        case .looksLikeAnswer(let reason): return "looks like an answer, not a cleanup (\(reason))"
        }
    }

    /// Lowercased, curly apostrophes straightened, leading punctuation
    /// dropped.
    static func normalized(_ text: String) -> String {
        String(text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .drop { !$0.isLetter && !$0.isNumber })
    }

    /// `phrase` at the start of `text`, ending on a word boundary.
    static func startsWithWords(_ text: String, _ phrase: String) -> Bool {
        guard text.hasPrefix(phrase) else { return false }
        guard let next = text.dropFirst(phrase.count).first else { return true }
        return !(next.isLetter || next.isNumber) || !(phrase.last?.isLetter ?? false)
    }

    /// `phrase` anywhere in `text` as whole words.
    static func containsWords(_ text: String, _ phrase: String) -> Bool {
        var search = text.startIndex..<text.endIndex
        while let range = text.range(of: phrase, range: search) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            let boundaryBefore = before.map { !($0.isLetter || $0.isNumber) } ?? true
            let boundaryAfter = after.map { !($0.isLetter || $0.isNumber) } ?? true
            if boundaryBefore && boundaryAfter { return true }
            search = range.upperBound..<text.endIndex
        }
        return false
    }

    /// CJK and other scripts written without spaces: a whitespace word count
    /// means nothing for them, so a translation into one skips the ratio.
    static func hasUnspacedScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0x0E00...0x0E7F: return true
            default: return false
            }
        }
    }

    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).filter { token in
            token.contains { $0.isLetter || $0.isNumber }
        }.count
    }

    public static func ratio(raw: String, output: String) -> Double {
        let rawWords = wordCount(raw)
        guard rawWords > 0 else { return 1 }
        return Double(wordCount(output)) / Double(rawWords)
    }

    /// Openers an assistant uses and a dictation essentially never does.
    /// Phrases a speaker plausibly starts with ("sure", "here's", "it
    /// seems") are deliberately absent; and any opener the speaker actually
    /// said anywhere in the raw text is ignored.
    static let answerOpeners = [
        "certainly", "i'd be happy", "i would be happy", "i can help", "as an ai",
        "as a language model", "i'm sorry, but", "i apologize", "cleaned text", "cleaned transcript",
        "corrected text", "here is the cleaned", "here's the cleaned", "here is the corrected",
        "here's the corrected", "it seems like your transcript", "it looks like your transcript",
        "you're welcome", "you are welcome", "based on the information you", "could you please provide",
    ]

    public static func evaluate(raw: String, output: String, guard outputGuard: ModeOutputGuard) -> ModeOutputCheck {
        if let reason = answerReason(raw: raw, output: output) {
            return .looksLikeAnswer(reason)
        }
        let rawWords = wordCount(raw)
        if hasUnspacedScript(output) != hasUnspacedScript(raw) { return .ok }
        guard rawWords >= ModeOutputGuard.minimumWordsForRatio else {
            // A ratio means little this short, but "Thank you." turning into
            // two sentences of reply is still an answer, not a cleanup.
            let outputWords = wordCount(output)
            if outputWords > rawWords * 2 + 4 {
                return .tooLong(ratio: rawWords == 0 ? Double(outputWords) : Double(outputWords) / Double(rawWords))
            }
            return .ok
        }
        let ratio = ratio(raw: raw, output: output)
        if ratio < outputGuard.minRatio { return .tooShort(ratio: ratio) }
        if ratio > outputGuard.maxRatio { return .tooLong(ratio: ratio) }
        return .ok
    }

    static func answerReason(raw: String, output: String) -> String? {
        let lowered = normalized(output)
        let rawLowered = normalized(raw)
        for opener in answerOpeners where startsWithWords(lowered, opener) {
            // The speaker really said it — possibly after filler the mode
            // rightly removed ("um, you're welcome to join").
            if containsWords(rawLowered, opener) { continue }
            return "starts with \"\(opener)\""
        }
        if lowered.contains("<transcript>") || lowered.contains("</transcript>") {
            return "echoes the <transcript> tags"
        }
        return nil
    }
}
