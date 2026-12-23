import ArgumentParser
import Foundation
import VoxCore
import VoxKit

/// `vox recordings`: the audio kept by `output.keep_recordings`.
struct Recordings: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "recordings",
        abstract: "List kept dictation recordings, compare two models on them, or delete them.",
        discussion: """
            Recordings are kept only when output.keep_recordings is on (off by \
            default): one compressed .aac (AAC) file per session history entry, in the \
            recordings folder of the support directory. They never leave this Mac.
            """,
        subcommands: [List.self, Eval.self, Clear.self],
        defaultSubcommand: List.self
    )
}

extension Recordings {
    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List sessions that have a kept recording, newest first."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Flag(help: "Print JSON instead of text.")
        var json = false

        func run() async throws {
            let paths = configOptions.paths
            let config = (try? configOptions.loadConfig()) ?? VoxConfig()
            let store = RecordingStore(paths: paths)
            let entries = (try? SessionHistory(paths: paths, limit: nil).entries()) ?? []
            let sessions = RecordingEval.candidates(entries: entries, store: store)
            if json {
                struct Item: Encodable {
                    let id: UUID
                    let createdAt: Date
                    let model: String
                    let audioDurationMs: Int?
                    let bytes: Int64
                    let transcript: String
                }
                let sizes = Dictionary(store.recordings().map { ($0.id, $0.bytes) }, uniquingKeysWith: { a, _ in a })
                let items = sessions.map {
                    Item(id: $0.id, createdAt: $0.startedAt ?? $0.createdAt, model: $0.model,
                         audioDurationMs: $0.audioDurationMs, bytes: sizes[$0.id] ?? 0, transcript: $0.rawTranscript ?? $0.transcript)
                }
                Stdout.write(try VoxJSON.string(items, pretty: true))
                return
            }
            let usage = store.usage()
            let shown = RecordingRetention.display(setting: config.output.keepRecordings, hasRecordings: usage.count > 0)
            if shown == .notSet {
                Stderr.write("output.keep_recordings is not set (an older vox may have removed it): these are kept and don't expire, and nothing new is recorded. Set a period, or `off` to delete them.")
            }
            Stdout.write("Keep recordings: \(shown.label) · \(usage.count) recording\(usage.count == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file))")
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            for entry in sessions {
                let seconds = entry.audioDurationMs.map { String(format: "%5.1fs", Double($0) / 1000) } ?? "     ?"
                let text = (entry.rawTranscript ?? entry.transcript).replacingOccurrences(of: "\n", with: " ")
                let preview = text.count > 60 ? String(text.prefix(59)) + "…" : text
                Stdout.write("\(entry.id.uuidString.prefix(8))  \(formatter.string(from: entry.startedAt ?? entry.createdAt))  \(seconds)  \(entry.model.padding(toLength: 9, withPad: " ", startingAt: 0))  \(preview)")
            }
        }
    }

    struct Eval: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "eval",
            abstract: "Re-transcribe every kept recording with two models and compare them.",
            discussion: """
                Prints the word error rate of model B against model A (A is the \
                reference, so this measures how much they disagree, not which is \
                right) and a word diff per session: [-only in A-]{+only in B+}. \
                Both models must be installed (`vox models download`). Raw \
                transcription only: no mode, no LLM, nothing leaves this Mac. \
                Session history is not changed.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Reference model, e.g. small.en.")
        var modelA: String

        @Argument(help: "Model to compare against it, e.g. base.en.")
        var modelB: String

        @Option(help: "Only the newest N sessions with a recording.")
        var limit: Int?

        @Flag(help: "Only list sessions whose transcripts differ.")
        var changedOnly = false

        @Flag(help: "Print one JSON object instead of text.")
        var json = false

        @Flag(help: "Pretty-print JSON output.")
        var pretty = false

        @Flag(name: .shortAndLong, help: "Suppress progress on stderr.")
        var quiet = false

        func run() async throws {
            WhisperLogging.configure(verbose: false)
            let paths = configOptions.paths
            let config = (try? configOptions.loadConfig()) ?? VoxConfig()
            do {
                for model in [modelA, modelB] { _ = try Retranscriber.installedModel(model, paths: paths) }
            } catch let error as VoxError {
                error.printToStderr()
                throw ExitCode(error.exitCode)
            }
            let store = RecordingStore(paths: paths)
            let entries = (try? SessionHistory(paths: paths, limit: nil).entries()) ?? []
            guard !RecordingEval.candidates(entries: entries, store: store, limit: limit).isEmpty else {
                let error = VoxError.config(
                    "No sessions with a kept recording",
                    detail: "Turn on output.keep_recordings (Settings › Insights › Privacy & data) and dictate."
                )
                error.printToStderr()
                throw ExitCode(error.exitCode)
            }
            let retranscriber = Retranscriber(paths: paths)
            let quiet = quiet
            let report = await RecordingEval.run(
                entries: entries, store: store, modelA: modelA, modelB: modelB, limit: limit,
                transcribe: { url, model in try await retranscriber.transcribe(audioAt: url, model: model, config: config) },
                onProgress: { done, total in if !quiet { Stderr.write("Transcribed \(done)/\(total)…") } }
            )
            if json {
                Stdout.write(try VoxJSON.string(report, pretty: pretty))
                return
            }
            Stdout.write(Self.render(report, changedOnly: changedOnly))
        }

        static func render(_ report: RecordingEval.Report, changedOnly: Bool) -> String {
            var lines: [String] = []
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            for session in report.sessions {
                if changedOnly, session.score?.edits == 0 { continue }
                var header = "\(session.id.uuidString.prefix(8))  \(formatter.string(from: session.createdAt))"
                if let score = session.score {
                    header += String(format: "  WER %.1f%%  (%d edit%@ / %d words)", score.wer * 100, score.edits, score.edits == 1 ? "" : "s", score.words)
                }
                lines.append(header)
                if let error = session.errorA { lines.append("  \(report.modelA) failed: \(error)") }
                if let error = session.errorB { lines.append("  \(report.modelB) failed: \(error)") }
                if let diff = session.diff {
                    lines.append(session.score?.edits == 0 ? "  (identical) \(diff)" : "  \(diff)")
                }
                lines.append("")
            }
            let total = report.total
            lines.append(String(
                format: "%@ vs %@: WER %.1f%% over %d session%@ (%d words, %d substitutions, %d insertions, %d deletions); %d identical, %d failed",
                report.modelB, report.modelA, report.wer * 100, report.compared, report.compared == 1 ? "" : "s",
                total.words, total.substitutions, total.insertions, total.deletions, report.identical, report.failed
            ))
            lines.append("A is the reference: WER measures disagreement, not accuracy. [-only in \(report.modelA)-]{+only in \(report.modelB)+}")
            return lines.joined(separator: "\n")
        }
    }

    struct Clear: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "clear",
            abstract: "Delete every kept recording. Session history stays."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Flag(help: "Delete without asking (required when not run from a terminal).")
        var yes = false

        func run() async throws {
            let store = RecordingStore(paths: configOptions.paths)
            let usage = store.usage()
            let confirmation = DestructiveConfirmation.deleteRecordings(count: usage.count, bytes: Int64(usage.bytes))
            let interactive = isatty(FileHandle.standardInput.fileDescriptor) == 1 && isatty(FileHandle.standardError.fileDescriptor) == 1
            switch CLIConfirmation.decide(yes: yes, interactive: interactive, ask: {
                Stderr.write("\(confirmation.title)\n\(confirmation.message)")
                FileHandle.standardError.write(Data(CLIConfirmation.prompt.utf8))
                return readLine()
            }) {
            case .confirmed:
                break
            case .declined:
                Stderr.write("Cancelled. Nothing was deleted.")
                throw ExitCode(1)
            case .needsYes:
                Stderr.write("\(confirmation.message) Run again with --yes to confirm.")
                throw ExitCode(1)
            }
            let deleted = store.deleteAll()
            Stdout.write("Deleted \(deleted) recording\(deleted == 1 ? "" : "s").")
        }
    }
}
