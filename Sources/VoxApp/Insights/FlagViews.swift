import SwiftUI
import VoxKit

/// A flagged dictation as History shows it: the stored issue, plus what the
/// owner said they said (from its `flag` correction) and whether its clip is
/// on disk.
struct FlaggedIssue: Equatable, Sendable {
    var issue: Issue
    var said: String?
    var clip: Bool

    static func load(paths: VoxPaths) -> [UUID: FlaggedIssue] {
        let store = IssueStore(paths: paths)
        let issues = store.issues()
        guard !issues.isEmpty else { return [:] }
        let truths = Dictionary(paths.privateData.correctionLog.entries().map { ($0.id, $0.after) }, uniquingKeysWith: { _, last in last })
        return Dictionary(uniqueKeysWithValues: issues.map { issue in
            (issue.session, FlaggedIssue(
                issue: issue,
                said: issue.correction.flatMap { truths[$0] },
                clip: FileManager.default.fileExists(atPath: store.audioURL(for: issue.session).path)
            ))
        })
    }

    /// The instant Smooth check, in a line; nil when it found nothing.
    var checkLine: String? {
        guard let instant = issue.instant, instant.smoothSuspect else { return nil }
        return "Smooth may have dropped: " + instant.deleted.map { "“\($0)”" }.joined(separator: " ")
    }
}

/// Vox window › History › Flag as Wrong…: the optional "What did you say?"
/// and what flagging keeps (FR-6.1, 6.2).
struct FlagSheet: View {
    @ObservedObject var model: InsightsModel
    let item: InsightsSessionItem
    @State private var said = ""
    var onDone: () -> Void = {}

    private var hasClip: Bool { model.recordedSessions.contains(item.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Flag as wrong").font(.title3.bold())
            Text("Vox keeps a copy of this dictation so you can see what went wrong: what Vox heard, what was pasted, the mode and model. It stays on this Mac.")
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let pasted = item.text?.pasted {
                Text(InsightsFormat.oneLine(pasted))
                    .lineLimit(3)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("What did you say? (optional)").font(.headline)
                TextEditor(text: $said)
                    .voxEditor()
                    .frame(height: 64)
                    .accessibilityLabel("What did you say? (optional)")
                Text("Saved as what you meant, to measure Vox against. It never changes your vocabulary, and stays with your corrections until you clear session history, even if you unflag.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Label(
                hasClip
                    ? "This clip is kept until you unflag it, even past your recordings setting."
                    : "No recording is kept for this dictation, so only the text is saved.",
                systemImage: hasClip ? "waveform" : "text.alignleft"
            )
            .font(.callout)
            .foregroundStyle(VoxTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { onDone() }.keyboardShortcut(.cancelAction)
                Button("Flag") {
                    model.flag(item, said: said)
                    onDone()
                }
                .voxButton(.primary)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// The expanded History row of a flagged dictation: what the instant check
/// found, what the owner said, the clip, and Unflag.
struct FlaggedIssueBox: View {
    let flagged: FlaggedIssue
    let unflag: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label("Flagged as wrong", systemImage: "flag.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(VoxTheme.warningText)
                Text(InsightsFormat.clock(flagged.issue.flaggedAt))
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                Spacer(minLength: 8)
                Button("Unflag", action: unflag)
                    .voxButton(.secondary, size: .small)
                    .help("Removes the flag and deletes its kept clip. Your answer to \"What did you say?\" stays with your corrections until you clear session history.")
            }
            if let check = flagged.checkLine {
                Text(check)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let said = flagged.said {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("You said").font(.caption.weight(.semibold)).foregroundStyle(VoxTheme.secondaryText)
                    Text(said).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(flagged.clip ? "Clip kept until you unflag it." : "No clip kept; text only.")
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(VoxTheme.warningText.opacity(0.45)))
    }
}
