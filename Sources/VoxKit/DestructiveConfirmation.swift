import Foundation

/// The wording and buttons of a confirmation before Vox deletes data for
/// good, shared by the app's alert and the CLI's prompt so both say the
/// same thing. The app shows it as a critical alert whose default button
/// (Return) is Cancel; the destructive button is never the default.
public struct DestructiveConfirmation: Equatable, Sendable {
    public let title: String
    public let message: String
    /// The destructive button ("Clear History").
    public let confirmTitle: String
    public static let cancelTitle = "Cancel"

    static func count(_ n: Int, _ noun: String, _ plural: String? = nil) -> String {
        "\(n) \(n == 1 ? noun : plural ?? noun + "s")"
    }

    /// What `SessionHistory.clear()` erases besides the transcripts,
    /// recordings and words sidecars: one phrase per `PrivateDataEraser`
    /// `.historyCleared` target, by file or folder name. A test fails when
    /// the eraser gains a target this list doesn't name.
    public static let historyClearedTargets: [String: String] = [
        "suggestions.json": "vocabulary suggestions",
        "corrections.jsonl": "corrections",
        "decisions.jsonl": "your decisions on suggestions",
        "rule-stats.json": "rule stats",
        "issues": "flagged issues with their audio",
        "gold.json": "ideal outputs saved for evaluation",
        "gold-log.jsonl": "ideal outputs saved for evaluation",
        "outputs.json": "evaluation results",
        "runs.jsonl": "evaluation results",
        "picks.json": "your blind comparison picks",
    ]

    /// Clearing session history (Privacy & data › Session history).
    public static func clearHistory(entries: Int, recordings: Int) -> DestructiveConfirmation {
        DestructiveConfirmation(
            title: "Clear all session history?",
            message: "This deletes \(count(entries, "transcript")) from session history, "
                + "\(count(recordings, "kept recording")) and the word timing files that go with them, "
                + "any history Vox set aside because it couldn't be read, "
                + "and what Vox learned from them: vocabulary suggestions, corrections, your decisions on suggestions, "
                + "rule stats, flagged issues with their audio, ideal outputs saved for evaluation, evaluation results, and your blind comparison picks. "
                + "Your vocabulary rules are kept, and so are your Insights stats. "
                + "This can't be undone.",
            confirmTitle: "Clear History"
        )
    }

    /// Lowering the history limit below what history holds: the next
    /// dictation drops the oldest entries (and their recordings and words).
    public static func trimHistory(limit: Int, entries: Int) -> DestructiveConfirmation {
        let dropped = max(0, entries - limit)
        return DestructiveConfirmation(
            title: "Keep only the last \(limit) dictations?",
            message: "History holds \(entries). The next dictation deletes the oldest \(count(dropped, "transcript")), "
                + "with their kept recordings and word timing files. Insights stats are kept. This can't be undone.",
            confirmTitle: "Keep \(limit)"
        )
    }

    /// Deleting every kept recording (Privacy & data, `vox recordings clear`).
    public static func deleteRecordings(count n: Int, bytes: Int64) -> DestructiveConfirmation {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return DestructiveConfirmation(
            title: "Delete all recordings?",
            message: "This deletes the audio of \(count(n, "kept recording")) (\(size)) from this Mac, and the audio of flagged issues. "
                + "Session history, its text and Insights are kept. This can't be undone.",
            confirmTitle: "Delete Recordings"
        )
    }

    /// Keep recordings → Off with recordings kept.
    public static func stopKeepingRecordings(count n: Int, bytes: Int64) -> DestructiveConfirmation {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return DestructiveConfirmation(
            title: "Stop keeping recordings?",
            message: "Turning this off also deletes the audio of \(count(n, "kept recording")) (\(size)) and of flagged issues. "
                + "Session history and its text are kept. This can't be undone.",
            confirmTitle: "Turn Off and Delete"
        )
    }

    /// Privacy & data's "Delete flagged clips" and `vox issues delete-clips`.
    public static func deleteFlaggedClips(count n: Int, bytes: Int64) -> DestructiveConfirmation {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return DestructiveConfirmation(
            title: "Delete flagged clips?",
            message: "This deletes the audio of \(count(n, "flagged dictation")) (\(size)) from this Mac. "
                + "The flags and their text are kept. This can't be undone.",
            confirmTitle: "Delete Clips"
        )
    }

    /// Privacy & data's "Delete all Insights data" and `vox stats forget --all`.
    public static let deleteInsightsData = DestructiveConfirmation(
        title: "Delete all Insights data?",
        message: "This deletes every stats row, category, topic and summary, and any session history Vox set aside because "
            + "it couldn't be read. Current session history is kept; clear it under Session history. This can't be undone.",
        confirmTitle: "Delete Insights Data"
    )

    /// "Delete all topics and summaries" and `vox stats forget --summaries-only`.
    public static let deleteSummaries = DestructiveConfirmation(
        title: "Delete all topics and summaries?",
        message: "This deletes every LLM topic and summary. Usage stats are kept, and sessions still in history can be analyzed again. "
            + "This can't be undone.",
        confirmTitle: "Delete Summaries"
    )

    /// The history file Vox couldn't read.
    public static let deleteHistoryBackups = DestructiveConfirmation(
        title: "Delete the set-aside session history?",
        message: "This deletes the history file Vox couldn't read, with the transcripts it holds. Recordings that belonged to it "
            + "are deleted at the next cleanup. The current history is kept. This can't be undone.",
        confirmTitle: "Delete"
    )

    /// Deleting every saved ideal output (Privacy & data, `vox gold remove all`).
    /// `nil` when they can't be counted (a `gold.json` this Vox can't read).
    public static func deleteIdeals(count n: Int?) -> DestructiveConfirmation {
        DestructiveConfirmation(
            title: n.map { "Delete \(count($0, "ideal output"))?" } ?? "Delete all ideal outputs?",
            message: "This deletes the ideal outputs you saved for evaluation, with the transcripts copied into them, "
                + "the models' outputs scored against them and your blind picks between those outputs. "
                + "Session history is kept. This can't be undone.",
            confirmTitle: "Delete"
        )
    }

    /// Deleting every evaluation result (Evaluation, `vox eval reset`).
    public static func deleteEvalResults(count n: Int) -> DestructiveConfirmation {
        DestructiveConfirmation(
            title: "Delete \(count(n, "evaluation result"))?",
            message: "This deletes every scored output and the run history. Ideal outputs, prompt versions and your blind picks are kept, "
                + "and the next run scores them again. This can't be undone.",
            confirmTitle: "Delete"
        )
    }

    /// Privacy & data's Delete for the evaluation engine's data derived from
    /// your dictations: the models' outputs, the run log and your picks.
    public static func deleteEvaluationData(outputs: Int, picks: Int) -> DestructiveConfirmation {
        DestructiveConfirmation(
            title: "Delete evaluation results and picks?",
            message: "This deletes \(count(outputs, "scored output")) (the models' rewrites of your dictations), the run history "
                + "and \(count(picks, "blind pick")). Ideal outputs and prompt versions are kept. This can't be undone.",
            confirmTitle: "Delete"
        )
    }

    /// After excluding an app from Insights, or `vox stats forget --app`.
    public static func forgetApp(_ name: String) -> DestructiveConfirmation {
        DestructiveConfirmation(
            title: "Also delete existing Insights data for \(name)?",
            message: "New dictations in \(name) are no longer recorded, and existing ones are never sent for analysis. "
                + "This also deletes their stats, topics and summaries now. Session history is kept. This can't be undone.",
            confirmTitle: "Delete Existing Data"
        )
    }

    /// `vox stats forget --before`.
    public static func forgetBefore(_ day: String) -> DestructiveConfirmation {
        DestructiveConfirmation(
            title: "Delete Insights data from before \(day)?",
            message: "This deletes the stats, topics and summaries of every dictation before \(day). Session history is kept. "
                + "This can't be undone.",
            confirmTitle: "Delete"
        )
    }

    /// Meetings › Delete.
    public static func deleteMeeting(_ title: String) -> DestructiveConfirmation {
        DestructiveConfirmation(
            title: "Delete \u{201C}\(title)\u{201D}?",
            message: "This deletes the meeting's transcript, speaker names and notes, and Vox's copy of its recording. "
                + "The file you imported is not touched. This can't be undone.",
            confirmTitle: "Delete Meeting"
        )
    }

    /// Meetings › Meeting notes › Delete.
    public static let deleteMeetingNotes = DestructiveConfirmation(
        title: "Delete these meeting notes?",
        message: "The transcript is kept, and you can write new notes from it. This can't be undone.",
        confirmTitle: "Delete Notes"
    )
}

/// How a destructive CLI command decides to go ahead: `--yes`, or a typed
/// "yes" at an interactive prompt. Without a terminal (a script, a pipe) and
/// without `--yes`, it never deletes.
public enum CLIConfirmation {
    public enum Outcome: Equatable {
        case confirmed
        case declined
        /// Not interactive and no `--yes`.
        case needsYes
    }

    /// `ask` shows the prompt and returns the typed line (nil at EOF).
    public static func decide(yes: Bool, interactive: Bool, ask: () -> String?) -> Outcome {
        if yes { return .confirmed }
        guard interactive else { return .needsYes }
        let answer = ask()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return answer == "yes" || answer == "y" ? .confirmed : .declined
    }

    /// The prompt line, after the confirmation's title and message.
    public static let prompt = "Type yes (or y) to continue, anything else to cancel: "
}
