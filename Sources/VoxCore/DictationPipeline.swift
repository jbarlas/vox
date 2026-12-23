import Foundation
import VoxKit

/// record → transcribe → mode, shared verbatim by the CLI and the menu bar app
/// so a hotkey dictation and an agent's `vox record` cannot drift apart.
public final class DictationPipeline {
    public struct Options: Sendable {
        /// Overrides `config.defaultMode`.
        public var modeName: String?
        /// Overrides `RecordingConfig.maxDurationSeconds`.
        public var timeout: Double?
        /// Transcribe this file instead of opening the microphone.
        public var inputFile: URL?
        /// Write the captured audio here for debugging.
        public var saveAudioTo: URL?

        public init(
            modeName: String? = nil,
            timeout: Double? = nil,
            inputFile: URL? = nil,
            saveAudioTo: URL? = nil
        ) {
            self.modeName = modeName
            self.timeout = timeout
            self.inputFile = inputFile
            self.saveAudioTo = saveAudioTo
        }
    }

    public enum Stage: Sendable {
        case recording
        case transcribing
        /// The final transcription is ready (before any mode). UI only: the
        /// live-text bubble swaps its frozen preview for this text.
        case transcribed(String)
        case processingMode(String)
        /// An LLM mode's request is actually being sent — after the blank-
        /// transcript skip and the client's setup checks, either of which
        /// can end the mode without any request.
        case awaitingLLM(mode: String, model: String)
        case finished
    }

    private let config: VoxConfig
    private let paths: VoxPaths
    private let engine: TranscriptionEngine
    private let modeRunner: ModeRunner
    private let modelManager: ModelManager
    private let capture: AudioCapture
    /// Menu bar app only; the CLI never passes one. Sees copies of the audio
    /// while recording, is stopped (synchronously, never awaited) before the
    /// final pass, and cannot influence `RecordResult`.
    private let preview: LivePreviewRunner?
    /// User terms plus corpus-seeded ones, loaded once here from the cached
    /// `corpus.json` — a small JSON read, never an extraction.
    private let vocabulary: [VocabularyEntry]
    /// Set by a stop that arrives before the microphone is open — a
    /// press-and-hold release during model loading, typically.
    private let stopRequested = Flag()
    /// Set by `cancelRecording()`: whatever was captured is thrown away.
    private let cancelRequested = Flag()
    private let audioLock = NSLock()
    private var _capturedAudio: PCMAudio?

    /// The microphone audio of the last `run`, for `output.keep_recordings`.
    /// `nil` for a run from an input file: that audio already exists.
    public var capturedAudio: PCMAudio? {
        audioLock.lock()
        defer { audioLock.unlock() }
        return _capturedAudio
    }

    private func setCapturedAudio(_ audio: PCMAudio) {
        audioLock.lock()
        _capturedAudio = audio
        audioLock.unlock()
    }

    public init(
        config: VoxConfig,
        paths: VoxPaths = VoxPaths(),
        engine: TranscriptionEngine? = nil,
        modeRunner: ModeRunner? = nil,
        modelManager: ModelManager? = nil,
        preview: LivePreviewRunner? = nil
    ) {
        self.config = config
        self.paths = paths
        self.preview = preview
        self.engine = engine ?? WhisperEngine()
        self.modeRunner = modeRunner ?? ModeRunner(llmConfig: config.llm)
        self.modelManager = modelManager ?? ModelManager(paths: paths)
        self.capture = AudioCapture(config: config.recording)
        self.vocabulary = PromptBuilder.vocabulary(config: config, paths: paths)
    }

    /// Stops an in-flight recording; the pipeline then continues to transcribe
    /// what it already has. This is what the hotkey release calls.
    public func stopRecording() {
        stopRequested.set()
        capture.stop()
    }

    /// Stops an in-flight recording and discards it: `run` throws
    /// `.cancelled` instead of transcribing. An accidental single tap of a
    /// hold-or-double-tap hotkey ends up here.
    public func cancelRecording() {
        cancelRequested.set()
        stopRecording()
    }

    public var isRecording: Bool { capture.isRecording }

    public func run(
        options: Options = Options(),
        onStage: (@Sendable (Stage) -> Void)? = nil,
        onLevel: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RecordResult {
        let startedAt = Date()
        let modeName = options.modeName ?? config.defaultMode
        guard let mode = config.mode(named: modeName) else {
            throw VoxError.config(
                "Unknown mode '\(modeName)'",
                detail: "Defined modes: \(config.modes.map(\.name).joined(separator: ", "))"
            )
        }
        guard let model = config.resolvedModel else {
            throw VoxError.config("Unknown model '\(config.model)'")
        }

        // Resolve the model before opening the microphone: a multi-hundred-MB
        // download must not happen while the user is already talking.
        let modelPath = try await modelManager.ensureAvailable(model)

        var timings = RecordTimings()
        let audio: PCMAudio
        let stopReason: StopReason

        if let inputFile = options.inputFile {
            let clock = Date()
            audio = try AudioNormalizer.pcm(fromFileAt: inputFile)
            timings.normalizeMs = Self.elapsedMs(since: clock)
            stopReason = .endOfInput
        } else {
            guard !stopRequested.isSet else {
                throw VoxError(
                    code: .cancelled,
                    message: "Recording was stopped before the microphone opened"
                )
            }
            let clock = Date()
            let preview = self.preview
            let capture = self.capture
            preview?.preload()
            // Whatever ends the recording (stop, cancel, an error), the
            // preview stops with it, before anything else happens.
            defer { preview?.stop() }
            let output = try await capture.record(timeout: options.timeout) { event in
                switch event {
                case .level(let level): onLevel?(level)
                // Only once the engine is running: a cue any earlier invites
                // the user to start talking before anything is captured.
                case .started:
                    preview?.start { range in capture.samples(in: range) }
                    onStage?(.recording)
                case .audio(let total, let level):
                    preview?.audioDidGrow(totalSamples: total, levelDB: level)
                }
            }
            // Synchronous: cancels any preview decode in flight so the final
            // pass has the GPU. Never awaited (DESIGN.md §2).
            preview?.stop()
            timings.recordingMs = Self.elapsedMs(since: clock)
            guard !cancelRequested.isSet else {
                throw VoxError(code: .cancelled, message: "Recording was cancelled")
            }
            audio = output.audio
            stopReason = output.stopReason
            // A misclick: short and never above the silence threshold. Discard
            // it without transcribing (nothing delivered, not kept as a
            // recording or a session). A short clip with speech energy (a
            // brisk "no") is still transcribed.
            if DictationGate.isAccidental(
                audioDurationMs: audio.durationMilliseconds,
                peakLevelDB: DictationGate.peakLevelDB(of: audio.samples),
                minimumSeconds: config.recording.minimumDurationSeconds,
                silenceThresholdDB: config.recording.silenceThresholdDB
            ) {
                let finishedAt = Date()
                timings.totalMs = Self.elapsedMs(since: startedAt, until: finishedAt)
                onStage?(.finished)
                return RecordResult(
                    transcript: "", rawTranscript: "", mode: mode.name, modeKind: mode.kind, model: model.id,
                    language: nil, durationMs: timings.totalMs, audioDurationMs: audio.durationMilliseconds,
                    stopReason: stopReason, startedAt: startedAt, finishedAt: finishedAt, timings: timings,
                    skipReason: .tooShort
                )
            }
            setCapturedAudio(audio)
        }

        if let saveAudioTo = options.saveAudioTo {
            try AudioNormalizer.writeWAV(audio, to: saveAudioTo)
        }

        onStage?(.transcribing)
        let transcribeClock = Date()
        // The same builder `Retranscriber` uses, so re-transcribing the kept
        // recording with this config reproduces this prompt exactly.
        let prompt = PromptBuilder.build(entries: vocabulary)
        let transcription = try await engine.transcribe(
            TranscriptionRequest(
                audio: audio,
                modelPath: modelPath,
                language: config.language,
                initialPrompt: prompt.text
            )
        )
        timings.transcribeMs = Self.elapsedMs(since: transcribeClock)
        onStage?(.transcribed(transcription.text))

        onStage?(.processingMode(mode.name))
        let modeClock = Date()
        // Whisper has already succeeded by this point, so a failure here
        // (an LLM call, typically) degrades to the raw transcript rather
        // than losing it — the caller still gets usable output, plus
        // modeError to know the mode itself didn't run.
        let modeResult: ModeResult
        let modeError: VoxError?
        do {
            modeResult = try await modeRunner.run(
                transcript: transcription.text,
                mode: mode,
                vocabulary: vocabulary,
                seededToRemote: config.sendsSeededVocabToRemoteLLM
            ) { model in
                onStage?(.awaitingLLM(mode: mode.name, model: model))
            }
            modeError = nil
        } catch {
            // The fallback is exactly what whisper.cpp returned: the app and
            // CLI report it as the raw transcript, so nothing may rewrite it.
            modeResult = ModeResult(text: transcription.text, mode: mode.name, kind: mode.kind)
            modeError = VoxError.wrap(error, code: .llm, message: "Mode '\(mode.name)' failed")
        }
        timings.modeMs = Self.elapsedMs(since: modeClock)

        let finishedAt = Date()
        timings.totalMs = Self.elapsedMs(since: startedAt, until: finishedAt)
        onStage?(.finished)

        return RecordResult(
            transcript: modeResult.text,
            rawTranscript: transcription.text,
            mode: modeResult.mode,
            modeKind: modeResult.kind,
            model: model.id,
            llmModel: modeResult.llmModel,
            language: transcription.language,
            durationMs: timings.totalMs,
            audioDurationMs: audio.durationMilliseconds,
            stopReason: stopReason,
            startedAt: startedAt,
            finishedAt: finishedAt,
            timings: timings,
            modeError: modeError,
            skipReason: modeResult.skipReason,
            words: transcription.words,
            prompt: prompt
        )
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    private static func elapsedMs(since start: Date, until end: Date = Date()) -> Int {
        Int((end.timeIntervalSince(start) * 1000).rounded())
    }
}
