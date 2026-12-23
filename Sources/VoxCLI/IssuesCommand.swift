import ArgumentParser
import Foundation
import VoxKit

/// `vox issues`: dictations flagged as wrong (TECH-DESIGN FR-6.1–6.4, 6.7).
struct Issues: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "issues",
        abstract: "Flag dictations Vox got wrong, list them, or export them.",
        discussion: """
            A flag snapshots what Vox heard, what it pasted, the mode, model and \
            prompt, and checks whether Smooth dropped words. With a kept \
            recording, the clip is copied into the issues folder and kept until \
            you unflag it, even past output.keep_recordings. Everything stays on \
            this Mac, in the issues folder of the support directory.
            """,
        subcommands: [FlagCommand.self, Unflag.self, List.self, Show.self, Export.self, DeleteClips.self],
        defaultSubcommand: List.self
    )

    /// A session in history by id, unique id prefix, or `last`.
    static func resolveSession(_ query: String, paths: VoxPaths) throws -> SessionEntry {
        let entries = (try? SessionHistory(paths: paths, limit: nil).entries()) ?? []
        if query.lowercased() == "last" {
            guard let newest = entries.first else { throw ValidationError("Session history is empty.") }
            return newest
        }
        return try resolve(query, among: entries, id: \.id, noun: "session in history")
    }

    /// A flagged dictation by id or unique id prefix.
    static func resolveIssue(_ query: String, store: IssueStore) throws -> Issue {
        try resolve(query, among: store.issues(), id: \.session, noun: "flagged dictation")
    }

    private static func resolve<T>(_ query: String, among items: [T], id: KeyPath<T, UUID>, noun: String) throws -> T {
        let needle = query.trimmingCharacters(in: .whitespaces).uppercased()
        guard !needle.isEmpty else { throw ValidationError("Give an id.") }
        let matches = items.filter { $0[keyPath: id].uuidString.hasPrefix(needle) }
        switch matches.count {
        case 1: return matches[0]
        case 0: throw ValidationError("No \(noun) matches '\(query)'.")
        default: throw ValidationError("'\(query)' matches \(matches.count); give more of the id.")
        }
    }

    static func line(_ issue: Issue) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let text = issue.snapshot.output.replacingOccurrences(of: "\n", with: " ")
        let preview = text.count > 56 ? String(text.prefix(55)) + "…" : text
        let marks = [
            issue.instant?.smoothSuspect == true ? "smooth?" : nil,
            issue.snapshot.audio != nil ? "clip" : nil,
            issue.correction != nil ? "said" : nil,
        ].compactMap { $0 }.joined(separator: ",")
        return "\(issue.session.uuidString.prefix(8))  \(formatter.string(from: issue.flaggedAt))  \(issue.snapshot.mode.padding(toLength: 8, withPad: " ", startingAt: 0))  \(marks.padding(toLength: 18, withPad: " ", startingAt: 0))  \(preview)"
    }

    /// What `--json` prints for one issue: the stored issue plus G.
    struct Item: Encodable {
        var issue: Issue
        var said: String?
        var clip: Bool

        init(_ issue: Issue, store: IssueStore) {
            self.issue = issue
            self.said = store.truth(for: issue)
            self.clip = FileManager.default.fileExists(atPath: store.audioURL(for: issue.session).path)
        }
    }
}

extension Issues {
    struct FlagCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "flag",
            abstract: "Flag a dictation as wrong.",
            discussion: """
                Flags a session in history: its id (or a unique prefix, as `vox \
                recordings list` shows), or `last`. --said stores what you \
                actually said as ground truth; it never changes your vocabulary. \
                Flagging again updates --said and --note.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Session id, unique prefix, or `last`.")
        var session: String

        @Option(help: "What you actually said (optional ground truth).")
        var said: String?

        @Option(help: "A note for yourself.")
        var note: String?

        @Flag(help: "Print JSON instead of text.")
        var json = false

        func run() throws {
            let paths = configOptions.paths
            let entry = try Issues.resolveSession(session, paths: paths)
            let store = IssueStore(paths: paths)
            let result: IssueStore.FlagResult?
            do {
                result = try store.flag(entry.id, said: said, note: note)
            } catch let error as IssueError {
                Stderr.write("vox: \(error)")
                throw ExitCode(1)
            }
            guard let result else {
                Stderr.write("vox: session history was cleared while flagging; nothing was saved.")
                throw ExitCode(1)
            }
            if json {
                Stdout.write(try VoxJSON.string(Issues.Item(result.issue, store: store), pretty: true))
                return
            }
            Stdout.write("\(result.updated ? "Updated" : "Flagged") \(entry.id.uuidString.prefix(8)).")
            if result.keptClip {
                Stdout.write("This clip is kept until you unflag it, even past your recordings setting.")
            } else if !RecordingStore(paths: paths).hasRecording(entry.id) {
                Stdout.write("No kept recording, so only the text is logged.")
            }
            if let instant = result.issue.instant, instant.smoothSuspect {
                Stdout.write("Smooth may have dropped: " + instant.deleted.map { "“\($0)”" }.joined(separator: " "))
            }
        }
    }

    struct Unflag: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "unflag",
            abstract: "Remove a flag and its kept clip."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Flagged session id or unique prefix.")
        var session: String

        func run() throws {
            let store = IssueStore(paths: configOptions.paths)
            let issue = try Issues.resolveIssue(session, store: store)
            do {
                try store.unflag(issue.session)
            } catch let error as IssueError {
                Stderr.write("vox: \(error)")
                throw ExitCode(1)
            }
            Stdout.write("Unflagged \(issue.session.uuidString.prefix(8)).")
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List flagged dictations, newest first."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Flag(help: "Print JSON instead of text.")
        var json = false

        func run() throws {
            let store = IssueStore(paths: configOptions.paths)
            let issues = store.issues()
            if json {
                Stdout.write(try VoxJSON.string(issues.map { Issues.Item($0, store: store) }, pretty: true))
                return
            }
            let usage = store.audioUsage()
            Stdout.write("\(issues.count) flagged · \(usage.count) clip\(usage.count == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file))")
            for issue in issues { Stdout.write(Issues.line(issue)) }
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Show one flagged dictation: what you said, what Vox heard, what it pasted."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Flagged session id or unique prefix.")
        var session: String

        @Flag(help: "Print JSON instead of text.")
        var json = false

        func run() throws {
            let store = IssueStore(paths: configOptions.paths)
            let issue = try Issues.resolveIssue(session, store: store)
            let item = Issues.Item(issue, store: store)
            if json {
                Stdout.write(try VoxJSON.string(item, pretty: true))
                return
            }
            let snapshot = issue.snapshot
            Stdout.write("Session   \(issue.session.uuidString)")
            Stdout.write("Flagged   \(ISO8601.string(from: issue.flaggedAt))")
            Stdout.write("Mode      \(snapshot.mode) · \(snapshot.model)\(snapshot.app.map { " · \($0)" } ?? "")")
            if let said = item.said { Stdout.write("You said  \(said)") }
            Stdout.write("Vox heard \(snapshot.raw ?? "(not kept)")")
            Stdout.write("Pasted    \(snapshot.output)")
            if let prompt = snapshot.prompt { Stdout.write("Prompt    \(prompt)") }
            if let instant = issue.instant {
                Stdout.write(instant.smoothSuspect
                    ? "Check     Smooth may have dropped: " + instant.deleted.map { "“\($0)”" }.joined(separator: " ")
                    : "Check     No dropped words found.")
            }
            Stdout.write("Clip      \(item.clip ? store.audioURL(for: issue.session).path : "none")")
            if let note = issue.note { Stdout.write("Note      \(note)") }
        }
    }

    struct Export: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Export flagged dictations: manifest.jsonl plus their clips.",
            discussion: """
                Writes into a new folder, owner-only. The export holds your \
                private audio and transcripts, so it refuses a git work tree \
                (--allow-repo) and a synced folder: iCloud Drive, a cloud storage \
                provider, an older Dropbox, OneDrive, Google Drive, Syncthing or \
                Resilio folder, or Desktop and Documents while iCloud syncs them \
                (--allow-synced), and a network volume (--allow-network).
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "A new (or empty) folder.")
        var directory: String

        @Flag(help: "Allow a destination inside a git work tree.")
        var allowRepo = false

        @Flag(help: "Allow a destination that syncs to the cloud.")
        var allowSynced = false

        @Flag(help: "Allow a destination on a network volume.")
        var allowNetwork = false

        func run() throws {
            let destination = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath).standardizedFileURL
            do {
                let summary = try IssueExporter(paths: configOptions.paths)
                    .export(to: destination, allowRepo: allowRepo, allowSynced: allowSynced, allowNetwork: allowNetwork)
                Stdout.write("Exported \(summary.issues) flagged dictation\(summary.issues == 1 ? "" : "s") and \(summary.clips) clip\(summary.clips == 1 ? "" : "s") to \(destination.path). It holds private audio and text.")
            } catch let refusal as IssueExporter.Refusal {
                Stderr.write("vox: \(refusal)")
                throw ExitCode(1)
            } catch let erased as IssueExporter.ErasedDuringExport {
                Stderr.write("vox: \(erased)")
                throw ExitCode(1)
            }
        }
    }

    struct DeleteClips: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "delete-clips",
            abstract: "Delete every flagged clip. The flags stay, text only."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Flag(help: "Delete without asking (required when not run from a terminal).")
        var yes = false

        func run() throws {
            let store = IssueStore(paths: configOptions.paths)
            let usage = store.audioUsage()
            try confirmDestructive(.deleteFlaggedClips(count: usage.count, bytes: usage.bytes), yes: yes)
            let deleted = try store.deleteFlaggedClips()
            Stdout.write("Deleted \(deleted) flagged clip\(deleted == 1 ? "" : "s").")
        }
    }
}
