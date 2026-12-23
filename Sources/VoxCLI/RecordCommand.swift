import AppKit
import ArgumentParser
import Foundation
import VoxCore
import VoxKit

struct RecordOptions: ParsableArguments {
    @OptionGroup var configOptions: ConfigOptions

    @Option(name: .shortAndLong, help: "Mode to apply. Defaults to the configured default mode.")
    var mode: String?

    @Option(help: "Model to use for this run, overriding the configured one.")
    var model: String?

    @Option(help: "Language code to pin, or 'auto' to detect.")
    var language: String?

    @Option(
        name: .shortAndLong,
        help: "Where the transcript goes: clipboard, autoPaste, stdout, json, or none."
    )
    var output: OutputConfig.Destination?

    @Option(name: .shortAndLong, help: "Stop recording after this many seconds.")
    var timeout: Double?

    @Option(help: "Write the captured audio to this WAV file.")
    var saveAudio: String?

    @Flag(help: "Pretty-print JSON output.")
    var pretty = false

    @Flag(name: .shortAndLong, help: "Suppress progress messages on stderr.")
    var quiet = false

    @Flag(name: .shortAndLong, help: "Also print whisper.cpp's own native logs to stderr.")
    var verbose = false
}

extension OutputConfig.Destination: ExpressibleByArgument {
    public init?(argument: String) {
        // Accept auto_paste, auto-paste, and autoPaste equally.
        let normalized = argument.replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        guard
            let match = OutputConfig.Destination.allCases.first(where: {
                $0.rawValue.lowercased() == normalized
            })
        else { return nil }
        self = match
    }

    public static var allValueStrings: [String] {
        OutputConfig.Destination.allCases.map(\.rawValue)
    }
}

struct Record: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "record",
        abstract: "Record from the microphone and transcribe.",
        discussion: """
            Recording stops on silence, at --timeout, or on Ctrl+C (which still \
            transcribes what was captured).
            """
    )

    @OptionGroup var options: RecordOptions

    func run() async throws {
        try await RecordRunner(options: options, inputFile: nil).run()
    }
}

struct Transcribe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcribe",
        abstract: "Transcribe an existing audio file, or a session's kept recording, instead of the microphone.",
        discussion: """
            Uses the same pipeline, modes, and output routing as `vox record`, so \
            it is also the way to exercise Vox on a machine with no microphone.

            --session re-transcribes a past dictation from its kept recording \
            (output.keep_recordings), for example with another --model. The id \
            (or a unique prefix of it) is listed by `vox recordings list`. The \
            session's history entry is left as it was, and no new entry is written. \
            A --session run is local only: it uses the raw mode (no LLM) unless \
            --mode names another, prints to stdout (never the clipboard or a \
            paste) unless --output says otherwise, and never downloads a model: \
            the model, --model or the configured one, must be installed.
            """
    )

    @Argument(help: "Audio file to transcribe.")
    var file: String?

    @Option(help: "Re-transcribe this session's kept recording (id or unique prefix).")
    var session: String?

    @OptionGroup var options: RecordOptions

    func validate() throws {
        if (file == nil) == (session == nil) {
            throw ValidationError("Give either an audio file or --session <id>.")
        }
    }

    func run() async throws {
        if let session {
            let paths = options.configOptions.paths
            let url: URL
            do {
                let id = try RecordingSessions.resolve(session, paths: paths)
                url = RecordingStore(paths: paths).url(for: id)
                // Never download for a re-run: pick from what's installed.
                let model = try options.model ?? options.configOptions.loadConfig().model
                _ = try Retranscriber.installedModel(model, paths: paths)
            } catch {
                let voxError = (error as? VoxError) ?? VoxError.wrap(error, code: .config, message: "\(error)")
                voxError.printToStderr()
                throw ExitCode(voxError.exitCode)
            }
            // Local and side-effect free unless asked otherwise: no LLM mode,
            // nothing on the clipboard.
            var rerun = options
            rerun.mode = rerun.mode ?? "raw"
            rerun.output = rerun.output ?? .stdout
            try await RecordRunner(options: rerun, inputFile: url, isRerun: true).run()
            return
        }
        try await RecordRunner(
            options: options,
            inputFile: URL(fileURLWithPath: ((file ?? "") as NSString).expandingTildeInPath)
        ).run()
    }
}

/// Shared body of `record` and `transcribe`.
struct RecordRunner {
    let options: RecordOptions
    let inputFile: URL?
    /// A kept recording transcribed again: nothing is written to session
    /// history, Insights or recordings.
    var isRerun = false

    func run() async throws {
        // Before anything can reach whisper.cpp: the callbacks are global and
        // whisper.cpp logs from its very first call.
        WhisperLogging.configure(verbose: options.verbose)
        let startedAt = Date()
        // The terminal (or whatever launched vox), for Insights and the
        // per-app history rule. Read before recording, like the app does.
        let app = NSWorkspace.shared.frontmostApplication.map {
            AppRef(bundleID: $0.bundleIdentifier, name: $0.localizedName)
        }
        // Resolved before anything can fail so a failure is reported in the
        // shape the caller will parse — which config selects just as much as
        // `--output` does. An unreadable config leaves it nil and the error
        // goes to stderr, the only shape that is certainly right then.
        let earlyConfig = try? options.configOptions.loadConfig()
        let requestedDestination = options.output ?? earlyConfig?.output.destination
        do {
            let result = try await execute(app: app)
            if let rendered = result {
                Stdout.write(rendered)
            }
        } catch {
            let voxError = voxError(from: error)
            logFailure(voxError, startedAt: startedAt, config: earlyConfig, app: app)
            if requestedDestination == .json {
                let envelope = RecordEnvelope(error: voxError)
                Stdout.write((try? VoxJSON.string(envelope, pretty: options.pretty)) ?? #"{"ok":false}"#)
            } else {
                voxError.printToStderr()
            }
            throw ExitCode(voxError.exitCode)
        }
    }

    /// A hotkey/Ctrl+C tapped before the microphone opened isn't a failure
    /// worth a session entry, same judgment call the app makes.
    private func logFailure(_ error: VoxError, startedAt: Date, config: VoxConfig?, app: AppRef?) {
        guard !isRerun, let config, config.output.keepSessionHistory, error.code != .cancelled,
            config.insightsSettings.keepsSessionHistory(for: app?.bundleID)
        else { return }
        let history = SessionHistory(
            paths: options.configOptions.paths,
            limit: config.output.sessionHistoryLimit
        )
        try? history.append(
            SessionEntry(
                startedAt: startedAt,
                mode: options.mode ?? config.defaultMode,
                model: options.model ?? config.model,
                error: error
            )
        )
    }

    private func execute(app: AppRef?) async throws -> String? {
        var config = try options.configOptions.loadConfig()
        if let model = options.model {
            config.model = model
        }
        if let language = options.language {
            config.language = ConfigKeys.isUnset(language) ? nil : language
        }
        let destination = options.output ?? config.output.destination
        try config.validate()

        let paths = options.configOptions.paths
        let pipeline = DictationPipeline(config: config, paths: paths)
        let interrupt = InterruptHandler { pipeline.stopRecording() }
        interrupt.install()
        defer { interrupt.cancel() }

        let pipelineOptions = DictationPipeline.Options(
            modeName: options.mode,
            timeout: options.timeout,
            inputFile: inputFile,
            saveAudioTo: options.saveAudio.map {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)
            }
        )

        let quiet = options.quiet
        let result = try await pipeline.run(options: pipelineOptions) { stage in
            guard !quiet else { return }
            switch stage {
            case .recording:
                Stderr.write("Recording… (silence or Ctrl+C to stop)")
            case .transcribing:
                Stderr.write("Transcribing…")
            case .processingMode(let mode):
                Stderr.write("Applying mode '\(mode)'…")
            case .awaitingLLM(_, let model):
                Stderr.write("Waiting for \(model)…")
            case .transcribed, .finished:
                break
            }
        }

        let history = config.output.keepSessionHistory && !isRerun
            ? SessionHistory(paths: paths, limit: config.output.sessionHistoryLimit)
            : nil
        // Microphone dictations only: a transcribed file already exists. The
        // keeper checks `config.json` again before encoding and committing.
        let keepsRecording = inputFile == nil && config.keepsRecording(for: app?.bundleID)
        let recordings = keepsRecording ? RecordingKeeper(store: RecordingStore(paths: paths), background: false) : nil
        let router = OutputRouter(
            history: history,
            // `vox transcribe` of an existing file is not a dictation: no
            // stats row for it.
            insights: inputFile == nil ? InsightsRecorder(store: InsightsStore(paths: paths), config: config) : nil,
            recordings: recordings
        )
        defer {
            // The app sweeps on launch and daily; a CLI-only user gets the
            // same retention from here, per config.json as it is on disk
            // now. A missing key or an unreadable file deletes nothing.
            if !isRerun {
                RecordingStore(paths: paths).sweepPerConfig()
                // Words sidecars an older binary's history trim left behind.
                SessionHistory(paths: paths, limit: nil).sweepOrphanWords()
            }
        }
        let receipt = try router.deliver(
            result: result,
            destination: destination,
            pretty: options.pretty,
            restoreClipboard: config.output.restoresClipboardAfterPaste
                ? .blocking(OutputRouter.ClipboardRestore.pasteSettleDelay)
                : .never,
            app: app,
            source: .cli,
            audio: keepsRecording ? pipeline.capturedAudio : nil
        )
        let rendered = receipt.output
        if let backup = history?.lastSetAside {
            // Once, when it happens: the new history works as usual.
            Stderr.write(
                "Session history couldn't be read, so Vox moved it to \(backup.path) and started a new one. "
                    + "It still holds your earlier transcripts; delete it with Clear history or in Privacy & data."
            )
        }
        if !quiet {
            if result.skipReason == .tooShort {
                Stderr.write("Recording too short (under \(config.recording.minimumDurationSeconds)s): nothing transcribed.")
            }
            if let modeError = result.modeError {
                // whisper.cpp already succeeded; only the mode step (an LLM
                // call, typically) failed. result.raw_transcript is always
                // present regardless — this is specifically about what got
                // copied/pasted/printed as `result.transcript` this time.
                let fallback = result.fallback == .cleanup
                    ? "the transcript cleaned up without AI" : "the raw transcript"
                Stderr.write("\(modeError.message) — \(destination.rawValue) got \(fallback) instead.")
            }
            if destination == .clipboard, DictationGate.delivers(result.transcript) {
                Stderr.write("Copied \(result.transcript.count) characters to the clipboard.")
            }
        }
        return rendered
    }
}

/// Turns the first Ctrl+C into "stop recording and transcribe what we have",
/// which is how a human ends an open-ended `vox record`. A second Ctrl+C
/// aborts.
final class InterruptHandler {
    private let onInterrupt: () -> Void
    private var source: DispatchSourceSignal?
    private var fired = false

    init(onInterrupt: @escaping () -> Void) {
        self.onInterrupt = onInterrupt
    }

    func install() {
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if self.fired {
                Stderr.write("Aborted.")
                exit(VoxErrorCode.cancelled.exitCode)
            }
            self.fired = true
            Stderr.write("Stopping…")
            self.onInterrupt()
        }
        source.resume()
        self.source = source
    }

    func cancel() {
        source?.cancel()
        source = nil
        signal(SIGINT, SIG_DFL)
    }
}
