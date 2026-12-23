import Foundation

/// Why a dictation skipped work it would otherwise have done. Recorded in
/// `RecordResult` and session history.
public enum DictationSkipReason: String, Codable, Sendable, Equatable {
    /// The recording was shorter than `recording.min_duration_seconds` (a
    /// misclick or a tap): discarded without transcribing, nothing delivered.
    case tooShort
    /// The transcript had no letters or digits (whisper's "." or "..." for
    /// silence): nothing delivered, no LLM call.
    case noSpeech
    /// Fewer words than `llm.min_transcript_words`: the LLM was skipped and
    /// the local cleanup delivered instead.
    case tooFewWords
}

/// The cheap checks that keep an accidental or empty dictation from paying
/// for transcription or an LLM round trip.
public enum DictationGate {
    public static let defaultMinimumDurationSeconds = 0.4
    public static let defaultMinimumLLMWords = 2

    /// A recording this short is a misclick, not speech. `minimumSeconds`
    /// of 0 turns the check off.
    public static func isTooShort(audioDurationMs: Int, minimumSeconds: Double) -> Bool {
        minimumSeconds > 0 && Double(audioDurationMs) < minimumSeconds * 1000
    }

    /// Any letter or digit, in any script, after whisper's noise annotations
    /// ("[BLANK_AUDIO]") are removed.
    public static func hasSpeech(_ text: String) -> Bool {
        TextCleanup.stripNoiseAnnotations(text).contains { $0.isLetter || $0.isNumber }
    }

    /// Words for the LLM threshold: whitespace tokens with a letter or digit,
    /// except that a script written without spaces (Chinese, Japanese, Thai)
    /// counts each of its characters, so a whole unspaced sentence isn't one
    /// "word".
    public static func wordCount(_ text: String) -> Int {
        let words = ModeOutputCheck.wordCount(text)
        guard ModeOutputCheck.hasUnspacedScript(text) else { return words }
        let unspaced = text.unicodeScalars.filter { ModeOutputCheck.hasUnspacedScript(String($0)) }.count
        return max(words, unspaced)
    }

    /// Why an LLM mode should not send this transcript, or nil to send it.
    public static func llmSkipReason(for transcript: String, minimumWords: Int) -> DictationSkipReason? {
        guard hasSpeech(transcript) else { return .noSpeech }
        return wordCount(transcript) < minimumWords ? .tooFewWords : nil
    }

    /// Clipboard and paste only take text with something in it: an empty
    /// result never overwrites the clipboard or sends ⌘V.
    public static func delivers(_ transcript: String) -> Bool {
        !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
