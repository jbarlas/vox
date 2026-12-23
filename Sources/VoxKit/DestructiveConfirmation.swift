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

    /// Clearing session history (Privacy & data › Session history).
    public static func clearHistory(entries: Int, recordings: Int) -> DestructiveConfirmation {
        func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
        return DestructiveConfirmation(
            title: "Clear all session history?",
            message: "This deletes \(count(entries, "transcript")) from session history, "
                + "\(count(recordings, "kept recording")) and the word timing files that go with them, "
                + "plus any history Vox set aside because it couldn't be read. "
                + "Your vocabulary and its rules are kept, and so are your Insights stats. "
                + "This can't be undone.",
            confirmTitle: "Clear History"
        )
    }

    /// Deleting every kept recording (Privacy & data, `vox recordings clear`).
    public static func deleteRecordings(count: Int, bytes: Int64) -> DestructiveConfirmation {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return DestructiveConfirmation(
            title: "Delete all recordings?",
            message: "This deletes the audio of \(count) kept recording\(count == 1 ? "" : "s") (\(size)) from this Mac. "
                + "Session history, its text and Insights are kept. This can't be undone.",
            confirmTitle: "Delete Recordings"
        )
    }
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
    public static let prompt = "Type yes to continue, anything else to cancel: "
}
