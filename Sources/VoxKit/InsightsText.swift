import Foundation

/// Text measurements for Insights, kept in VoxKit so they are unit-tested.
public enum InsightsText {
    /// Words in `text`: whitespace-separated tokens containing at least one
    /// letter or digit, after whisper's noise annotations ("[BLANK_AUDIO]")
    /// are removed. A lone "—" or "..." is not a word.
    public static func wordCount(_ text: String) -> Int {
        TextCleanup.stripNoiseAnnotations(text)
            .split(whereSeparator: { $0.isWhitespace })
            .filter { token in token.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } }
            .count
    }

    /// Lowercased, trimmed, single-spaced: how free-form topics are grouped,
    /// so "Code Review" and "code  review " count together.
    public static func normalizeTopic(_ topic: String) -> String {
        topic.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}
