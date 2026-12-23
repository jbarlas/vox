import AVFoundation
import Foundation
import VoxKit

/// Writes captured audio as AAC in a raw ADTS stream (`.aac`): 16 kHz mono
/// at 24 kbit/s, about 3 KB a second of speech — 6 MB is a little over half
/// an hour of dictation. Speech stays clear enough to replay and to
/// re-transcribe.
///
/// Not `.m4a`: AVAudioFile reserves ~23 KB of padding in every MP4 file for
/// metadata, which for a typical few-second dictation is twice the audio.
public enum RecordingEncoder {
    public static let bitRate = 24_000

    public static func writeAAC(_ audio: PCMAudio, to url: URL) throws {
        guard !audio.isEmpty else {
            throw VoxError(code: .audio, message: "No audio to keep")
        }
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: PCMAudio.sampleRate, channels: 1, interleaved: false
            ),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.samples.count)),
            let channel = buffer.floatChannelData?[0]
        else {
            throw VoxError(code: .audio, message: "Could not allocate an encode buffer")
        }
        audio.samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: source.count)
        }
        buffer.frameLength = AVAudioFrameCount(audio.samples.count)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: PCMAudio.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        do {
            // Scoped so the file is closed (and its header finished) before
            // anyone moves it into place.
            let file = try AVAudioFile(
                forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
            )
            try file.write(from: buffer)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw VoxError.wrap(error, code: .audio, message: "Could not encode the recording")
        }
    }
}

/// Saves a finished dictation's audio under its session history id, when
/// `output.keep_recordings` is on. Best-effort throughout: a failed save is
/// dropped and never reaches the dictation.
public final class RecordingKeeper: @unchecked Sendable {
    public let store: RecordingStore
    /// The app encodes on a background queue so pasting never waits for it;
    /// the CLI encodes inline, since it exits right after delivering.
    private let queue: DispatchQueue?

    public init(store: RecordingStore, background: Bool) {
        self.store = store
        self.queue = background ? DispatchQueue(label: "ai.vox.recordings", qos: .utility) : nil
    }

    /// Hand over every finished dictation's audio: whether it is kept is
    /// decided here, from `config.json` as it is on disk (read off the
    /// caller's thread in the app), and again when the file is committed.
    /// With recordings off, or a config that can't be read, nothing is
    /// encoded or written.
    ///
    /// - Parameter bundleID: the dictation's app (excluded apps keep nothing).
    public func keep(_ audio: PCMAudio, id: UUID, bundleID: String?) {
        guard !audio.isEmpty else { return }
        // Read now, not when the encode starts: a delete-all in between
        // must drop this save.
        let generation = store.generation()
        if let queue {
            queue.async { [store] in Self.save(audio, id: id, bundleID: bundleID, generation: generation, store: store) }
        } else {
            Self.save(audio, id: id, bundleID: bundleID, generation: generation, store: store)
        }
    }

    /// Runs `body` once every save queued so far has finished, without
    /// blocking the caller.
    public func whenIdle(_ body: @escaping @Sendable () -> Void) {
        if let queue { queue.async(execute: body) } else { body() }
    }

    /// Waits for any queued save (tests and tooling; the app uses `whenIdle`).
    public func flush() {
        queue?.sync {}
    }

    private static func save(_ audio: PCMAudio, id: UUID, bundleID: String?, generation: Int, store: RecordingStore) {
        guard (try? ConfigStore(paths: store.paths).load())?.keepsRecording(for: bundleID) == true else { return }
        let partial = store.partialURL(for: id)
        do {
            try store.createDirectory()
            try? FileManager.default.removeItem(at: partial)
            try RecordingEncoder.writeAAC(audio, to: partial)
            // Dropped if recordings were turned off, the entry was cleared,
            // or everything was deleted while this was encoding.
            try store.commit(partialAt: partial, id: id, bundleID: bundleID, generation: generation)
        } catch {
            try? FileManager.default.removeItem(at: partial)
        }
    }
}

/// Runs a kept recording through Vox again with another installed model:
/// raw transcription, no mode. Used by Recent sessions' "Re-transcribe
/// with…" and `vox recordings eval`. Never downloads a model.
public final class Retranscriber: @unchecked Sendable {
    private let paths: VoxPaths
    private let engine: TranscriptionEngine

    public init(paths: VoxPaths, engine: TranscriptionEngine? = nil) {
        self.paths = paths
        self.engine = engine ?? WhisperEngine()
    }

    /// Installed model ids, in catalog order.
    public static func installedModels(paths: VoxPaths) -> [String] {
        ModelManager(paths: paths).installed().map(\.model.id)
    }

    public static func installedModel(_ id: String, paths: VoxPaths) throws -> (WhisperModel, URL) {
        guard let model = ModelCatalog.model(id: id) else {
            throw VoxError.config(
                "Unknown model '\(id)'",
                detail: "Known models: \(ModelCatalog.all.map(\.id).joined(separator: ", "))"
            )
        }
        let url = paths.modelFile(for: model)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw VoxError.model("Model '\(id)' is not installed", detail: "Run `vox models download \(id)` first.")
        }
        return (model, url)
    }

    /// The prompt a re-transcription runs with.
    public enum PromptChoice: Sendable, Equatable {
        /// What a dictation with the given config uses (`PromptBuilder`), so
        /// the same model reproduces the dictation.
        case dictation
        /// No `initial_prompt` at all.
        case none
        /// Exactly this prompt (a session's stored prompt, or a variant of it).
        case exact(String)
    }

    public struct Output: Sendable, Equatable {
        public var text: String
        /// Times are on the whole recording's timeline, even for a clip.
        public var words: [TimedWord]?
        public var prompt: PromptBuilder.Prompt

        /// The words sidecar for this text, for "Replace original".
        public var sidecar: WordsSidecar {
            WordsSidecar(raw: text, words: words ?? [], prompt: prompt)
        }
    }

    /// Raw text only, with the dictation prompt: Recent sessions' compare
    /// view and `vox recordings eval`.
    public func transcribe(
        audioAt url: URL, model id: String, config: VoxConfig,
        unloadAfter: Bool = false, cancel token: WhisperEngine.CancelToken = WhisperEngine.CancelToken()
    ) async throws -> String {
        try await transcribe(audioAt: url, model: id, config: config, prompt: .dictation, unloadAfter: unloadAfter, cancel: token).text
    }

    /// - Parameter prompt: `.dictation` builds the prompt from `config` and
    ///   the cached corpus exactly as `DictationPipeline` does.
    /// - Parameter clip: only this part of the recording, in milliseconds.
    /// - Parameter unloadAfter: release the model when done (the app's
    ///   re-transcriptions: the picked model must not stay resident next to
    ///   the dictation model). Queued behind the run on the engine's own
    ///   queue, so it never blocks the caller.
    /// - Parameter cancel: this run's own token, made by the caller before
    ///   the run starts, so a cancel is never lost: checked before decoding
    ///   the file, before whisper.cpp starts, and at each of its steps.
    public func transcribe(
        audioAt url: URL, model id: String, config: VoxConfig, prompt choice: PromptChoice, clip: Range<Int>? = nil,
        unloadAfter: Bool = false, cancel token: WhisperEngine.CancelToken = WhisperEngine.CancelToken()
    ) async throws -> Output {
        defer { if unloadAfter { (engine as? WhisperEngine)?.unloadModelWhenIdle() } }
        if token.isCancelled { throw VoxError(code: .cancelled, message: "Transcription was stopped") }
        let (_, modelPath) = try Self.installedModel(id, paths: paths)
        var audio = try AudioNormalizer.pcm(fromFileAt: url)
        if let clip {
            let range = AudioClip.sampleRange(milliseconds: clip, sampleRate: PCMAudio.sampleRate, sampleCount: audio.samples.count)
            audio = PCMAudio(samples: Array(audio.samples[range]))
        }
        let prompt: PromptBuilder.Prompt
        switch choice {
        case .dictation: prompt = PromptBuilder.dictationPrompt(config: config, paths: paths)
        case .none: prompt = .none
        case .exact(let text): prompt = PromptBuilder.Prompt(text: text, includedTerms: [], offeredTerms: 0)
        }
        let request = TranscriptionRequest(
            audio: audio,
            modelPath: modelPath,
            language: config.language,
            initialPrompt: prompt.text
        )
        let result: TranscriptionResult
        if let whisper = engine as? WhisperEngine {
            result = try await whisper.transcribe(request, cancel: token)
        } else {
            if token.isCancelled { throw VoxError(code: .cancelled, message: "Transcription was stopped") }
            result = try await engine.transcribe(request)
        }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = clip.map { max(0, $0.lowerBound) } ?? 0
        return Output(text: text, words: result.words.map { AudioClip.shift($0, byMs: offset) }, prompt: prompt)
    }
}
