import Foundation

/// The dictated text behind one Insights session, read from session history
/// (`sessions.json`, on this Mac only), for Recent sessions: what was pasted
/// or copied, and whisper's original transcript when it differs.
public struct InsightsSessionText: Sendable, Equatable {
    /// `SessionEntry.transcript`: the mode's output, exactly what was pasted
    /// or copied (whisper's own text for raw mode, or when the mode failed).
    public var pasted: String
    /// `SessionEntry.rawTranscript`, only when it says something different
    /// from `pasted`. Nil for raw mode, a failed mode (the original was
    /// pasted), or entries logged before the raw text was kept.
    public var original: String?
    /// The mode's error when it failed and the original transcript was
    /// pasted instead.
    public var modeFailure: String?

    public enum Tab: String, Sendable, CaseIterable {
        case pasted
        case original
    }

    public init(pasted: String, original: String? = nil, modeFailure: String? = nil) {
        self.pasted = pasted
        let trimmed = original?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let differs = !trimmed.isEmpty && trimmed != pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        self.original = differs ? original : nil
        self.modeFailure = modeFailure
    }

    /// Nil when the entry has no text: whisper failed, or nothing was said.
    public init?(entry: SessionEntry) {
        guard !entry.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // A mode failure keeps the dictation: success is false with the
        // original transcript delivered (DictationPipeline).
        let failure = entry.success == false ? (entry.errorMessage ?? "The mode failed") : nil
        self.init(pasted: entry.transcript, original: entry.rawTranscript, modeFailure: failure)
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

    public func contains(_ needle: String) -> Bool {
        pasted.localizedCaseInsensitiveContains(needle) || (original?.localizedCaseInsensitiveContains(needle) ?? false)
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
    /// Not in session history: cleared, trimmed by the history limit, or
    /// older than it.
    case notInHistory

    public var message: String {
        switch self {
        case .appSkipsHistory(let name): "\(name) is set to “Don't keep in session history”."
        case .noText: "This dictation produced no text."
        case .notInHistory: "It's no longer in session history (cleared, or past the history limit)."
        }
    }
}
