import ArgumentParser
import Foundation
import VoxKit

/// `vox gold`: the corpus of ideal outputs the evaluation engine scores
/// models and prompts against. The same store History's "Mark as Ideal"
/// and "Edit as Ideal" write.
struct GoldCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "gold",
        abstract: "Manage ideal outputs: what a mode should have produced for a past dictation.",
        discussion: """
            Each ideal pairs a dictation's raw transcript with the output you approve. \
            They are stored on this Mac (evals/gold.json), deleted when you clear \
            session history, and only ever sent to a model on this Mac.
            """,
        subcommands: [List.self, Add.self, Remove.self],
        defaultSubcommand: List.self
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List saved ideals, newest first.")

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Only ideals for this mode.")
        var mode: String?

        @Flag(help: "Print as JSON, with the full text.")
        var json = false

        func run() throws {
            do {
                let store = GoldStore(paths: configOptions.paths)
                var cases = try store.load()
                if let mode { cases = cases.filter { $0.mode == mode } }
                cases.sort { $0.revisedAt > $1.revisedAt }
                if json {
                    Stdout.write(try VoxJSON.string(cases, pretty: true))
                    return
                }
                guard !cases.isEmpty else {
                    Stderr.write("No ideals yet. Mark one in the Vox window's History, or run `vox gold add last`.")
                    return
                }
                let formatter = ISO8601DateFormatter()
                for item in cases {
                    let date = formatter.string(from: item.dictatedAt ?? item.createdAt)
                    Stdout.write("\(item.id.uuidString)  \(date)  \(item.scenario)  r\(item.revision)  \(item.source.rawValue)")
                    Stdout.write("  " + oneLine(item.ideal, limit: 100))
                }
                Stderr.write("\(cases.count) ideal\(cases.count == 1 ? "" : "s") · corpus \(GoldStore.version(of: try store.load()))")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save a dictation's ideal output.",
            discussion: """
                Without --text the delivered output is saved as is ("Mark as Ideal"). \
                Saving again for the same dictation revises its ideal.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "A session id from history, or `last`.")
        var session: String

        @Option(help: "The ideal output, when it differs from what was delivered.")
        var text: String?

        @Option(help: "The mode the ideal is for. Default: the dictation's own mode.")
        var mode: String?

        func run() throws {
            do {
                let paths = configOptions.paths
                let config = try configOptions.loadConfig()
                // Before reading the session: a clear in between drops the write.
                let stamp = EraseGeneration(paths: paths).capture()
                let entries = try SessionHistory(paths: paths, limit: nil).entries()
                let entry: SessionEntry?
                if session.lowercased() == "last" {
                    // The latest dictation, even a failed one (which then
                    // can't be an ideal), never an older one in its place.
                    entry = entries.first
                } else if let id = UUID(uuidString: session) {
                    entry = entries.first { $0.id == id }
                } else {
                    throw VoxError.config("'\(session)' is not a session id", detail: "Use `last`, or a dictation's id as sessions.json and `vox record` print it.")
                }
                guard let entry else { throw VoxError.config("No such dictation in session history") }
                let store = GoldStore(paths: paths)
                // Revising keeps the mode the ideal is saved under unless
                // --mode moves it.
                let saved = store.cases().first { $0.id == entry.id }
                let target = mode ?? saved?.mode ?? entry.mode
                guard config.mode(named: target) != nil else { throw VoxError.config("Unknown mode '\(target)'") }
                let app = InsightsStore(paths: paths).rows().first { $0.id == entry.id }?.app
                guard let gold = GoldCase(
                    session: entry, ideal: text ?? entry.transcript, source: text == nil ? .cli : .edited, mode: target, app: app
                ) else {
                    throw VoxError.config("That dictation can't be an ideal", detail: "It failed, or has no transcript.")
                }
                switch try store.save(gold, begunAt: stamp) {
                case .added(let saved): Stderr.write("Saved an ideal for \(saved.scenario) (\(saved.id.uuidString)).")
                case .revised(let saved): Stderr.write("Revised the ideal for \(saved.id.uuidString) (revision \(saved.revision)).")
                case .unchanged, .alreadySaved, .conflict: Stderr.write("That ideal is already saved.")
                case .notSaved: throw VoxError.config("Not saved: history was cleared meanwhile, or gold.json is from a newer Vox.")
                }
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove the ideal saved for a dictation, or all of them.")

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "A session id, or `all`.")
        var session: String

        @Flag(help: "With `all`: delete without asking (required when not run from a terminal).")
        var yes = false

        func run() throws {
            let store = GoldStore(paths: configOptions.paths)
            if session.lowercased() == "all" {
                let existing = store.cases().count
                let unusable = store.hasUnusableFile
                guard existing > 0 || unusable else { Stderr.write("No ideals saved."); return }
                if unusable {
                    Stderr.write("gold.json can't be read by this Vox; deleting it deletes every ideal in it.")
                }
                // Outside the catch below: a declined prompt exits as is.
                try confirmDestructive(.deleteIdeals(count: unusable ? nil : existing), yes: yes)
            }
            do {
                if session.lowercased() == "all" {
                    let unusable = store.hasUnusableFile
                    let count = try store.removeAll()
                    Stderr.write(unusable ? "Deleted gold.json." : "Removed \(count) ideal\(count == 1 ? "" : "s").")
                    return
                }
                guard let id = UUID(uuidString: session) else { throw VoxError.config("'\(session)' is not a session id") }
                if try store.remove(id) {
                    Stderr.write("Removed.")
                } else {
                    throw VoxError.config("No ideal is saved for \(session)")
                }
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }
}

private func oneLine(_ text: String, limit: Int) -> String {
    let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
    return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
}
