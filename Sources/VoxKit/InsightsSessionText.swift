import Foundation

/// The dictated text behind one Insights session, read from session history
/// (`sessions.json`, on this Mac only), for Recent sessions: what was pasted
/// or copied, and whisper's original transcript when it differs.
public struct InsightsSessionText: Sendable, Equatable {
    /// `SessionEntry.transcript`: the mode's output, exactly what was pasted
    /// or copied (whisper's own text for raw mode; when the mode failed, its
    /// local cleanup, or whisper's text as is).
    public var pasted: String
    /// `SessionEntry.rawTranscript`, only when it says something different
    /// from `pasted`. Nil for raw mode, a failed mode (the original was
    /// pasted), or entries logged before the raw text was kept.
    public var original: String?
    /// The mode's error when it failed and `fallback` was pasted instead.
    public var modeFailure: String?
    /// With `modeFailure`: what was pasted instead. `nil` means it isn't
    /// known (see `inferredFallback`), and the row then says only that the
    /// mode failed.
    public var fallback: ModeFallback?
    /// The model whose re-transcription replaced the original transcript
    /// (Recent sessions › Replace original transcript…).
    public var retranscribedWith: String?

    public enum Tab: String, Sendable, CaseIterable {
        case pasted
        case original
    }

    public init(pasted: String, original: String? = nil, modeFailure: String? = nil, fallback: ModeFallback? = nil) {
        self.pasted = pasted
        let trimmed = original?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let differs = !trimmed.isEmpty && trimmed != pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        self.original = differs ? original : nil
        self.modeFailure = modeFailure
        self.fallback = modeFailure == nil ? nil : fallback
    }

    /// The short marker in a row's meta line when the mode failed.
    public var modeFailureLabel: String? {
        guard modeFailure != nil else { return nil }
        return fallback == .cleanup ? "mode failed · cleaned up without AI" : "mode failed"
    }

    /// The sentence under the expanded text when the mode failed.
    public var modeFailureNote: String? {
        guard let modeFailure else { return nil }
        switch fallback {
        case .cleanup: return "\(modeFailure). Vox cleaned up the transcript without AI instead."
        case .raw: return "\(modeFailure). Vox delivered the original transcript instead."
        case nil: return "\(modeFailure)."
        }
    }

    /// Nil when the entry has no text: whisper failed, or nothing was said.
    public init?(entry: SessionEntry) {
        guard !entry.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // A mode failure keeps the dictation: success is false with the
        // local cleanup (or the original transcript) delivered
        // (DictationPipeline).
        let failure = entry.success == false ? (entry.errorMessage ?? "The mode failed") : nil
        self.init(
            pasted: entry.transcript, original: entry.rawTranscript, modeFailure: failure,
            fallback: Self.inferredFallback(for: entry)
        )
        self.retranscribedWith = entry.retranscribedWith
    }

    /// What a failed entry delivered, or nil when that can't be told. The
    /// stored `fallback` is the answer when present. An entry without it was
    /// written before the field existed, or rewritten by an older Vox that
    /// drops it; then only clear evidence counts:
    /// - re-transcribed (`retranscribedWith`/`retranscribedAt`): the raw
    ///   transcript is no longer what the fallback was made from, so nil;
    /// - the text is the raw transcript as is: `.raw`;
    /// - the text is exactly `TextCleanup` of the raw transcript: `.cleanup`;
    /// - anything else (no raw text, or text that is neither): nil.
    public static func inferredFallback(for entry: SessionEntry) -> ModeFallback? {
        guard entry.success == false else { return nil }
        if let fallback = entry.fallback { return fallback }
        guard entry.retranscribedWith == nil, entry.retranscribedAt == nil else { return nil }
        guard let raw = entry.rawTranscript?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let pasted = entry.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if pasted == raw { return .raw }
        if pasted == TextCleanup.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines) { return .cleanup }
        return nil
    }

    /// The Pasted text | Original transcript switch only shows when there
    /// are two different texts.
    public var showsSwitch: Bool { original != nil }

    /// What Copy puts on the clipboard for a tab. The original tab falls
    /// back to the pasted text when there is no separate original.
    public func text(for tab: Tab) -> String {
        switch tab {
        case .pasted: pasted
        case .original: original ?? pasted
        }
    }

    /// Search: either text, ignoring case and diacritics.
    public func contains(_ needle: String) -> Bool {
        Self.find(needle, in: pasted) != nil || original.flatMap { Self.find(needle, in: $0) } != nil
    }

    /// The search matches only the original transcript (a word the mode
    /// removed or changed): Recent sessions says so and opens on that tab.
    public func matchesOnlyOriginal(_ needle: String) -> Bool {
        let needle = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, let original, Self.find(needle, in: pasted) == nil else { return false }
        return Self.find(needle, in: original) != nil
    }

    /// A short excerpt of the original around the first match, on one line:
    /// "…them to whole weeks no whole days…".
    public func originalSnippet(around needle: String, context: Int = 40) -> String? {
        let needle = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let original else { return nil }
        let flat = original.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard let range = Self.find(needle, in: flat) else { return nil }
        let start = flat.index(range.lowerBound, offsetBy: -context, limitedBy: flat.startIndex) ?? flat.startIndex
        let end = flat.index(range.upperBound, offsetBy: context, limitedBy: flat.endIndex) ?? flat.endIndex
        var snippet = String(flat[start..<end]).trimmingCharacters(in: .whitespaces)
        if start > flat.startIndex { snippet = "…" + snippet }
        if end < flat.endIndex { snippet += "…" }
        return snippet
    }

    /// Case- and diacritic-insensitive, as the highlight in the app is.
    public static func find(_ needle: String, in text: String) -> Range<String.Index>? {
        guard !needle.isEmpty else { return nil }
        return text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive])
    }

    /// Session history as Recent sessions needs it: the text per session id
    /// (an Insights row has its `SessionEntry`'s id), and every id present.
    public struct Index: Sendable, Equatable {
        public var texts: [UUID: InsightsSessionText]
        public var ids: Set<UUID>

        public init(_ entries: [SessionEntry]) {
            var texts: [UUID: InsightsSessionText] = [:]
            for entry in entries {
                if let text = InsightsSessionText(entry: entry) { texts[entry.id] = text }
            }
            self.texts = texts
            ids = Set(entries.map(\.id))
        }

        public static let empty = Index([])
    }
}

/// Why a session's text can't be shown.
public enum InsightsTextMissing: Sendable, Equatable {
    /// The app is set to "Don't keep in session history".
    case appSkipsHistory(appName: String)
    /// In history, but with no text (the dictation failed).
    case noText
    /// Session history is turned off (`output.keep_session_history`).
    case historyOff
    /// Not in session history: cleared, past the history limit, or kept out
    /// by a setting in force at the time.
    case notInHistory

    public var message: String {
        switch self {
        case .appSkipsHistory(let name): "\(name) is set to “Don't keep in session history”."
        case .noText: "This dictation produced no text."
        case .historyOff: "Session history is turned off (Settings → Output → History)."
        case .notInHistory: "It's not in session history: it was cleared, is past the history limit, or history was off for it then."
        }
    }
}
