import Foundation
import VoxKit

/// whisper.cpp as the meetings recognizer: the same engine and model files
/// as dictation, with token timestamps for the per-word speaker split.
public struct WhisperMeetingRecognizer: MeetingSpeechRecognizer {
    public let engine: WhisperEngine
    public let modelPath: URL
    public let language: String?
    public let initialPrompt: String?
    public let cancel: WhisperEngine.CancelToken

    public init(engine: WhisperEngine, modelPath: URL, language: String?, initialPrompt: String?, cancel: WhisperEngine.CancelToken = .init()) {
        self.engine = engine
        self.modelPath = modelPath
        self.language = language
        self.initialPrompt = initialPrompt
        self.cancel = cancel
    }

    /// In chunks of about ten minutes (`MeetingChunks`), cut at quiet
    /// moments, so whisper's memory stays the size of one chunk however
    /// long the meeting is. The language found in the first chunk is kept
    /// for the rest.
    public func transcribe(samples: [Float], sampleRate: Double, progress: (@Sendable (Double) -> Void)?) async throws -> TimedTranscript {
        let starts = MeetingChunks.starts(samples: samples, sampleRate: sampleRate)
        let ends = Array(starts.dropFirst()) + [samples.count]
        var parts: [(offsetMs: Int, transcript: TimedTranscript)] = []
        var language = self.language
        let total = Double(max(samples.count, 1))
        for (start, end) in zip(starts, ends) {
            let before = Double(start) / total
            let share = Double(end - start) / total
            let request = TranscriptionRequest(
                audio: PCMAudio(samples: Array(samples[start..<end])),
                modelPath: modelPath,
                language: language,
                initialPrompt: initialPrompt,
                progress: progress.map { report in { @Sendable fraction in report(before + share * fraction) } }
            )
            let result = try await engine.transcribe(request, cancel: cancel)
            if language == nil || language == "auto" { language = result.language ?? language }
            parts.append((
                Int((Double(start) / sampleRate * 1000).rounded()),
                TimedTranscript(
                    text: result.text,
                    segments: result.segments.map { TimedSegment(text: $0.text, startMs: $0.startMs, endMs: $0.endMs) },
                    words: result.words,
                    language: result.language
                )
            ))
        }
        return MeetingChunks.join(parts)
    }
}

/// Picks the diarization backend this build has.
public enum MeetingDiarizers {
    /// The backend's own logs on stderr (`vox meeting transcribe -v`).
    nonisolated(unsafe) public static var verboseLogging = false

    /// The backend compiled into this build ("fluidaudio"), or `nil`.
    public static var backendName: String? {
        #if VOX_FLUIDAUDIO
        return FluidAudioDiarizer.backendName
        #else
        return nil
        #endif
    }

    /// Why speaker detection can't run on this Mac at all, whatever is
    /// installed, or `nil`. The backend and the app's download card share it,
    /// so the app never offers a download that can't help.
    public static var unsupportedHere: VoxError? {
        guard backendName != nil else {
            return VoxError.model(
                "This build of Vox has no speaker detection, so this transcript has one speaker",
                detail: "It was built with VOX_DIARIZER=none (see docs/meetings.md)."
            )
        }
        // A macOS 14 Core ML (BNNS) bug crashes FluidAudio's pipeline outright
        // (FluidAudio #878, fixed in macOS 15). A crash would take the
        // transcript with it; one speaker is the safe answer there.
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 15 {
            return VoxError.model(
                "Speaker detection needs macOS 15 or later, so this transcript has one speaker",
                detail: "A Core ML bug in macOS 14 crashes it (FluidAudio issue #878)."
            )
        }
        return nil
    }

    /// FluidAudio when this build has it and its models are installed;
    /// otherwise a diarizer that fails with the reason, which the
    /// transcriber turns into a one-speaker transcript.
    public static func make(paths: VoxPaths) -> Diarizer {
        let models = DiarizationModels(paths: paths)
        if let unsupported = unsupportedHere { return UnavailableDiarizer(error: unsupported) }
        #if VOX_FLUIDAUDIO
        guard models.isInstalled else { return UnavailableDiarizer(error: models.notInstalledError) }
        return FluidAudioDiarizer(models: models)
        #else
        return UnavailableDiarizer(error: VoxError.model(
            "This build of Vox has no speaker detection, so this transcript has one speaker",
            detail: "It was built with VOX_DIARIZER=none (see docs/meetings.md)."
        ))
        #endif
    }
}

/// Always fails with `error`: no backend.
public struct UnavailableDiarizer: Diarizer {
    public let error: VoxError
    public var name: String { "none" }
    public func diarize(_ request: DiarizationRequest, progress: (@Sendable (Double) -> Void)?) async throws -> [SpeakerTurn] {
        throw error
    }
}

/// One file → `SpeakerTranscript`, the way the CLI and the app both do it.
public struct MeetingFileTranscriber: Sendable {
    public let paths: VoxPaths
    public let engine: WhisperEngine
    public let diarizer: Diarizer

    public init(paths: VoxPaths, engine: WhisperEngine = WhisperEngine(), diarizer: Diarizer? = nil) {
        self.paths = paths
        self.engine = engine
        self.diarizer = diarizer ?? MeetingDiarizers.make(paths: paths)
    }

    /// - Parameters:
    ///   - model: an installed whisper model id; never downloaded here.
    ///   - original: the file the user picked, when `url` is Vox's own copy
    ///     of it: its name, title and date describe the meeting.
    public func transcribe(
        fileAt url: URL,
        describing original: URL? = nil,
        config: VoxConfig,
        model: String? = nil,
        speakerCount: Int? = nil,
        cancel: WhisperEngine.CancelToken = .init(),
        progress: (@Sendable (MeetingProgress) -> Void)? = nil
    ) async throws -> SpeakerTranscript {
        let modelID = model ?? config.model
        let (_, modelPath) = try Retranscriber.installedModel(modelID, paths: paths)
        let audio = try AudioNormalizer.pcm(fromFileAt: url)
        let recognizer = WhisperMeetingRecognizer(
            engine: engine, modelPath: modelPath, language: config.language,
            initialPrompt: PromptBuilder.dictationPrompt(config: config, paths: paths).text, cancel: cancel
        )
        let named = original ?? url
        let attributes = try? FileManager.default.attributesOfItem(atPath: named.path)
        let startedAt = (attributes?[.creationDate] as? Date) ?? (attributes?[.modificationDate] as? Date)
        return try await MeetingTranscriber(recognizer: recognizer, diarizer: diarizer).transcribe(
            samples: audio.samples,
            sampleRate: PCMAudio.sampleRate,
            options: .init(
                speakerCount: speakerCount,
                title: named.deletingPathExtension().lastPathComponent,
                startedAt: startedAt,
                sourceFile: named.lastPathComponent,
                model: modelID
            ),
            progress: progress
        )
    }
}
