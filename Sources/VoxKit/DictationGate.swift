import Foundation

/// Why a dictation skipped work it would otherwise have done. Recorded in
/// `RecordResult` and session history.
public enum DictationSkipReason: String, Codable, Sendable, Equatable {
    /// The recording was shorter than `recording.min_duration_seconds` and
    /// never rose above `recording.silence_threshold_db` (a misclick):
    /// discarded without transcribing, nothing delivered, not a session.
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

    /// Discard without transcribing only when the recording is both too short
    /// and never louder than the silence threshold: a brisk "no" is under
    /// 0.4 s but has speech energy, and must still be transcribed.
    public static func isAccidental(
        audioDurationMs: Int, peakLevelDB: Double, minimumSeconds: Double, silenceThresholdDB: Double
    ) -> Bool {
        isTooShort(audioDurationMs: audioDurationMs, minimumSeconds: minimumSeconds) && peakLevelDB <= silenceThresholdDB
    }

    /// The loudest 20 ms window's RMS level in dBFS (16 kHz samples), the
    /// same measure the recorder's silence detection uses. -160 for silence.
    public static func peakLevelDB(of samples: [Float], windowSamples: Int = 320) -> Double {
        guard !samples.isEmpty, windowSamples > 0 else { return -160 }
        var peak = -160.0
        var start = 0
        while start < samples.count {
            let end = min(start + windowSamples, samples.count)
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            let rms = (Double(sum) / Double(end - start)).squareRoot()
            if rms > 0 { peak = max(peak, 20 * log10(rms)) }
            start = end
        }
        return peak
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
        let text = TextCleanup.stripNoiseAnnotations(text)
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

    /// The result has text to hand over.
    public static func delivers(_ transcript: String) -> Bool {
        !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Clipboard and paste only take text with something in it: an empty
    /// result never overwrites the clipboard or sends ⌘V. `stdout`/`json`
    /// still print (a JSON caller reads `skip_reason`).
    public static func delivers(_ transcript: String, to destination: OutputConfig.Destination) -> Bool {
        switch destination {
        case .clipboard, .autoPaste: return delivers(transcript)
        case .stdout, .json, .none: return true
        }
    }

    /// Whether a result is a session at all: a discarded misclick writes no
    /// session history (it would take a history slot, evict a real entry and
    /// its kept recording, and become "last"), no Insights row, no recording.
    public static func recordsSession(_ result: RecordResult) -> Bool {
        result.skipReason != .tooShort
    }
}
