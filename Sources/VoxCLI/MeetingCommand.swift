import ArgumentParser
import Foundation
import VoxCore
import VoxKit

/// `vox meeting`: a recording → a transcript split by speaker, on this Mac.
struct Meeting: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "meeting",
        abstract: "Transcribe a meeting recording with speakers, rename speakers, or check speaker detection.",
        discussion: """
            Everything runs on this Mac: whisper.cpp for the words, a local \
            diarizer for who spoke when. Nothing is sent anywhere, and nothing \
            is written to session history, Insights or recordings.
            """,
        subcommands: [Transcribe.self, Relabel.self, Notes.self, Models.self],
        defaultSubcommand: Transcribe.self
    )
}

struct MeetingOutputOptions: ParsableArguments {
    @Option(help: "Output format: txt (labeled lines, `[0:02] Speaker 1: …`) or json. Default: json for a .json --out file or an in-place relabel, else txt.")
    var format: Format?

    @Option(name: .long, help: "Write to this file instead of stdout.")
    var out: String?

    @Option(
        name: .customLong("label"),
        help: ArgumentHelp("Name a speaker, e.g. --label 'Speaker 1=Alex'. Repeatable.", valueName: "SPEAKER=NAME")
    )
    var labels: [String] = []

    enum Format: String, ExpressibleByArgument, CaseIterable {
        case txt, json
        var renderer: SpeakerTranscriptFormat { self == .txt ? .txt : .json }
    }

    func assignments() throws -> [SpeakerLabels.Assignment] {
        try labels.map(SpeakerLabels.parse)
    }

    var outURL: URL? {
        out.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    }

    /// The format written: as asked, else json when the destination is a
    /// .json file (or `input`, for an in-place relabel), else txt.
    func resolvedFormat(updating input: URL? = nil) -> Format {
        if let format { return format }
        guard let outURL else { return .txt }
        if let input, Self.sameFile(outURL, input) { return .json }
        return outURL.pathExtension.lowercased() == "json" ? .json : .txt
    }

    /// Whether two paths name one file: by device and inode when both exist
    /// (catching links and aliases), else by the resolved path.
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let a = a.resolvingSymlinksInPath()
        let b = b.resolvingSymlinksInPath()
        let manager = FileManager.default
        if let x = try? manager.attributesOfItem(atPath: a.path), let y = try? manager.attributesOfItem(atPath: b.path),
            let xi = x[.systemFileNumber] as? NSNumber, let yi = y[.systemFileNumber] as? NSNumber,
            let xd = x[.systemNumber] as? NSNumber, let yd = y[.systemNumber] as? NSNumber
        {
            return xi == yi && xd == yd
        }
        return a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    func emit(_ transcript: SpeakerTranscript, updating input: URL? = nil) throws {
        let rendered = try resolvedFormat(updating: input).renderer.render(transcript)
        if let url = outURL {
            do {
                try Data(rendered.utf8).write(to: url, options: .atomic)
            } catch {
                throw VoxError(code: .output, message: "Couldn't write \(url.path)", detail: error.localizedDescription)
            }
        } else {
            FileHandle.standardOutput.write(Data(rendered.utf8))
        }
    }
}

extension Meeting {
    struct Transcribe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "transcribe",
            abstract: "Transcribe a recording and split it into speakers.",
            discussion: """
                Uses the configured whisper model (or --model), which must be \
                installed; it is never downloaded here. Speaker detection needs \
                its models (`vox meeting models`); without them the transcript \
                has one speaker and a warning says why. --speakers 1 skips \
                speaker detection.
                """
        )

        @Argument(help: "Audio file (m4a, wav, mp3, …).")
        var file: String

        @Option(help: "How many people speak, when you know it.")
        var speakers: Int?

        @Option(help: "Whisper model for this run, overriding the configured one.")
        var model: String?

        @OptionGroup var output: MeetingOutputOptions
        @OptionGroup var configOptions: ConfigOptions

        @Flag(name: .shortAndLong, help: "Suppress progress messages on stderr.")
        var quiet = false

        @Flag(name: .shortAndLong, help: "Also print whisper.cpp's and the diarizer's own logs to stderr.")
        var verbose = false

        func run() async throws {
            WhisperLogging.configure(verbose: verbose)
            MeetingDiarizers.verboseLogging = verbose
            do {
                // Argument checks here rather than in validate(), so they
                // exit 2 like every other argument error.
                if let speakers, speakers < 1 { throw VoxError.config("--speakers must be at least 1") }
                let assignments = try output.assignments()
                let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
                if let outURL = output.outURL, MeetingOutputOptions.sameFile(outURL, url) {
                    throw VoxError.config("--out is the recording itself", detail: "Writing the transcript there would replace \(url.path). Choose another file.")
                }
                let config = try configOptions.loadConfig()
                let reporter = MeetingProgressLine(quiet: quiet)
                // Libraries' own stderr chatter (FluidAudio's [Profiling]
                // lines) only with -v; Vox's messages still show.
                if !verbose { StderrMute.begin() }
                defer { StderrMute.end() }
                var transcript = try await MeetingFileTranscriber(paths: configOptions.paths).transcribe(
                    fileAt: url, config: config, model: model, speakerCount: speakers
                ) { reporter.report($0) }
                StderrMute.end()
                if let warning = transcript.diarizationError, !quiet {
                    Stderr.write("vox: \(warning)")
                }
                try SpeakerLabels.apply(assignments, to: &transcript)
                try output.emit(transcript)
                if !quiet {
                    let count = transcript.speakers.count
                    Stderr.write("\(transcript.segments.count) segments, \(count) speaker\(count == 1 ? "" : "s").")
                }
            } catch {
                let voxError = voxError(from: error)
                voxError.printToStderr()
                throw ExitCode(voxError.exitCode)
            }
        }
    }

    struct Relabel: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "relabel",
            abstract: "Rename speakers in a saved JSON transcript, or convert it to txt.",
            discussion: """
                Reads a `vox meeting transcribe --format json` file. Without --out \
                it prints; give the same file as --out to update it in place \
                (always as JSON: --format txt onto the input is refused).
                """
        )

        @Argument(help: "A speaker transcript JSON file.")
        var file: String

        @OptionGroup var output: MeetingOutputOptions

        func run() async throws {
            do {
                let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
                let assignments = try output.assignments()
                if let outURL = output.outURL, MeetingOutputOptions.sameFile(outURL, url), output.format == .txt {
                    throw VoxError.config("--format txt would replace the JSON transcript with text", detail: "Write the text to another file or to stdout; an in-place relabel stays JSON.")
                }
                var transcript = try SpeakerTranscriptFile.read(Data(contentsOf: url))
                try SpeakerLabels.apply(assignments, to: &transcript)
                try output.emit(transcript, updating: url)
            } catch {
                let voxError = voxError(from: error)
                voxError.printToStderr()
                throw ExitCode(voxError.exitCode)
            }
        }
    }

    struct Notes: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "notes",
            abstract: "Write meeting notes (summary and action items) for a saved JSON transcript with your local LLM.",
            discussion: """
                Uses the "meeting-notes" mode (built in; a mode of that name in \
                config.json replaces its prompt) through the configured LLM, \
                which must be on this Mac: a meeting holds other people's words. \
                Prints the notes. --save also stores them in the JSON file's \
                "notes", kept apart from the transcript, unless the file changed \
                while they were written. A failure changes nothing.
                """
        )

        @Argument(help: "A speaker transcript JSON file.")
        var file: String

        @Flag(help: "Store the notes in the JSON file too.")
        var save = false

        @OptionGroup var configOptions: ConfigOptions

        @Flag(name: .shortAndLong, help: "Suppress progress messages on stderr.")
        var quiet = false

        func run() async throws {
            do {
                let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
                let original = try Data(contentsOf: url)
                var transcript = try SpeakerTranscriptFile.read(original)
                let writer = MeetingNotesWriter(config: try configOptions.loadConfig())
                guard writer.isLocal else { throw writer.notLocalError }
                if !quiet { Stderr.write("Writing notes with \(writer.endpoint.model)…") }
                let notes = try await writer.write(transcript)
                Stdout.write(notes.text)
                if save {
                    // Writing notes takes minutes: if the file changed
                    // meanwhile (a relabel, say), saving the copy read at the
                    // start would undo it. The notes are printed above either way.
                    guard (try? Data(contentsOf: url)) == original else {
                        throw VoxError(code: .output, message: "\(url.lastPathComponent) changed while the notes were being written, so they weren't saved", detail: "The notes are printed above; run again to save them.")
                    }
                    transcript.notes = notes
                    try Data(try SpeakerTranscriptFormat.json.render(transcript).utf8).write(to: url, options: .atomic)
                    if !quiet { Stderr.write("Saved to \(url.path).") }
                }
            } catch {
                let voxError = voxError(from: error)
                voxError.printToStderr()
                throw ExitCode(voxError.exitCode)
            }
        }
    }

    struct Models: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "models",
            abstract: "Show, download or remove the speaker detection models.",
            subcommands: [Status.self, Download.self, Remove.self],
            defaultSubcommand: Status.self
        )

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "status", abstract: "Show whether speaker detection is installed.")
            @OptionGroup var configOptions: ConfigOptions

            func run() async throws {
                let models = DiarizationModels(paths: configOptions.paths)
                Stdout.write("Backend: \(MeetingDiarizers.backendName ?? "none (built with VOX_DIARIZER=none)")")
                Stdout.write("Models:  \(DiarizationModels.repository) @ \(DiarizationModels.revision.prefix(7)), \(DiarizationModels.sizeDescription), \(DiarizationModels.license)")
                Stdout.write("Folder:  \(models.directory.path)")
                Stdout.write(models.isInstalled ? "Status:  installed" : "Status:  not installed (`vox meeting models download`)")
            }
        }

        struct Download: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "download",
                abstract: "Download the speaker detection models from Hugging Face (about 22 MB), checking each file's SHA-256."
            )
            @OptionGroup var configOptions: ConfigOptions
            @Flag(help: "Download again even if installed.")
            var force = false
            @Flag(name: .shortAndLong, help: "Suppress progress messages on stderr.")
            var quiet = false

            func run() async throws {
                let models = DiarizationModels(paths: configOptions.paths)
                if models.isInstalled, !force {
                    Stdout.write("Already installed in \(models.directory.path).")
                    return
                }
                if !quiet {
                    Stderr.write("Downloading \(DiarizationModels.sizeDescription) from huggingface.co/\(DiarizationModels.repository)…")
                }
                let quiet = quiet
                final class Last: @unchecked Sendable { var decile = -1 }
                let last = Last()
                do {
                    try await models.download { fraction in
                        let decile = Int(fraction * 10)
                        guard !quiet, decile > last.decile else { return }
                        last.decile = decile
                        Stderr.write("\(decile * 10)%")
                    }
                } catch {
                    let voxError = voxError(from: error)
                    voxError.printToStderr()
                    throw ExitCode(voxError.exitCode)
                }
                Stdout.write("Installed in \(models.directory.path).")
                Stdout.write(DiarizationModels.attribution)
            }
        }

        struct Remove: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "remove", abstract: "Delete the speaker detection models.")
            @OptionGroup var configOptions: ConfigOptions

            func run() async throws {
                do {
                    try DiarizationModels(paths: configOptions.paths).remove()
                } catch {
                    let voxError = voxError(from: error)
                    voxError.printToStderr()
                    throw ExitCode(voxError.exitCode)
                }
                Stdout.write("Removed.")
            }
        }
    }
}

/// Progress on stderr, one line per 10 %, so a long file shows it's alive
/// without flooding a log.
private final class MeetingProgressLine: @unchecked Sendable {
    private let quiet: Bool
    private let lock = NSLock()
    private var lastTitle: String?
    private var lastDecile = -1

    init(quiet: Bool) { self.quiet = quiet }

    func report(_ progress: MeetingProgress) {
        guard !quiet else { return }
        lock.lock()
        defer { lock.unlock() }
        let decile = Int(progress.fraction * 10)
        guard progress.title != lastTitle || decile > lastDecile else { return }
        lastTitle = progress.title
        lastDecile = decile
        Stderr.write("\(progress.title) \(Int(progress.fraction * 100))%")
    }
}
