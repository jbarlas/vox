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
    static let answerOpeners = [
        "sure", "certainly", "of course", "here is", "here's", "here are", "i'd be happy",
        "i would be happy", "i can help", "as an ai", "as a language model", "i'm sorry, but",
        "i apologize", "cleaned text", "cleaned transcript", "the cleaned", "corrected text",
        "the transcript", "this transcript", "output:", "it seems", "it looks like your",
        "you're welcome", "you are welcome", "based on the information", "could you please provide",
        "please provide", "no problem",
    ]

    public static func evaluate(raw: String, output: String, guard outputGuard: ModeOutputGuard) -> ModeOutputCheck {
        if let reason = answerReason(raw: raw, output: output) {
            return .looksLikeAnswer(reason)
        }
        let rawWords = wordCount(raw)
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
        let lowered = output.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLowered = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for opener in answerOpeners where lowered.hasPrefix(opener) {
            // The speaker may really have said it ("Sure, let's meet at 3").
            let stripped = rawLowered.drop { !$0.isLetter }
            if stripped.hasPrefix(opener) { continue }
            return "starts with \"\(opener)\""
        }
        if lowered.contains("<transcript>") || lowered.contains("</transcript>") {
            return "echoes the <transcript> tags"
        }
        return nil
    }
}
