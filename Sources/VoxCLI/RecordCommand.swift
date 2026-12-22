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
        abstract: "Transcribe an existing audio file instead of the microphone.",
        discussion: """
            Uses the same pipeline, modes, and output routing as `vox record`, so \
            it is also the way to exercise Vox on a machine with no microphone.
            """
    )

    @Argument(help: "Audio file to transcribe.")
    var file: String

    @OptionGroup var options: RecordOptions

    func run() async throws {
        try await RecordRunner(
            options: options,
            inputFile: URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
        ).run()
    }
}

/// Shared body of `record` and `transcribe`.
struct RecordRunner {
    let options: RecordOptions
    let inputFile: URL?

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
        guard let config, config.output.keepSessionHistory, error.code != .cancelled,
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
            case .finished:
                break
            }
        }

        let history = config.output.keepSessionHistory
            ? SessionHistory(paths: paths, limit: config.output.sessionHistoryLimit)
            : nil
        let router = OutputRouter(
            history: history,
            // `vox transcribe` of an existing file is not a dictation: no
            // stats row for it.
            insights: inputFile == nil ? InsightsRecorder(store: InsightsStore(paths: paths), config: config) : nil
        )
        let rendered = try router.deliver(
            result: result,
            destination: destination,
            pretty: options.pretty,
            restoreClipboard: config.output.restoresClipboardAfterPaste
                ? .blocking(OutputRouter.ClipboardRestore.pasteSettleDelay)
                : .never,
            app: app,
            source: .cli
        )
        if !quiet {
            if let modeError = result.modeError {
                // whisper.cpp already succeeded; only the mode step (an LLM
                // call, typically) failed. result.raw_transcript is always
                // present regardless — this is specifically about what got
                // copied/pasted/printed as `result.transcript` this time.
                Stderr.write("\(modeError.message) — \(destination.rawValue) got the raw transcript instead.")
            }
            if destination == .clipboard {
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
