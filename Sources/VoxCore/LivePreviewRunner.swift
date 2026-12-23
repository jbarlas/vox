import Foundation
import VoxKit

/// The live preview's engine glue: a `LivePreviewSession` whose decodes run
/// on a separate `WhisperEngine` (its own whisper context and serial queue),
/// so the final pass never queues behind a preview decode and the preview
/// model never evicts the main one. It reads copies of the capture buffer
/// and reports snapshots to the UI; nothing it produces reaches
/// `RecordResult`.
///
/// Ported from PR #33's `LivePreviewRunner`, with each decode cancellable
/// (`WhisperEngine.CancelToken` → whisper.cpp's abort callback), a trimmed
/// `audio_ctx`, and a freeze on stop instead of a blank.
public final class LivePreviewRunner: @unchecked Sendable {
    public typealias SampleReader = @Sendable (Range<Int>) -> [Float]

    public let model: WhisperModel
    public let modelPath: URL
    private let engine: WhisperEngine
    private let lock = NSLock()
    private var reader: SampleReader?
    private var session: LivePreviewSession!

    /// Decoding on Metal needs few CPU threads; two leaves the audio thread
    /// and the final pass their headroom (DESIGN.md §1).
    public static let threadCount = 2
    /// Roughly 60 tokens of the vocabulary prompt, so seeded names look the
    /// same in the preview and the final text without slowing each decode.
    static let promptCharacterLimit = 240

    public init(
        model: WhisperModel,
        modelPath: URL,
        language: String?,
        initialPrompt: String?,
        interval: Double,
        speechThresholdDB: Double,
        engine: WhisperEngine,
        onSnapshot: @escaping @Sendable (LivePreviewSnapshot) -> Void
    ) {
        self.model = model
        self.modelPath = modelPath
        self.engine = engine
        let prompt = initialPrompt.map { String($0.prefix(Self.promptCharacterLimit)) }
        let scheduler = LivePreviewScheduler(
            sampleRate: PCMAudio.sampleRate, interval: interval, speechThresholdDB: speechThresholdDB
        )
        session = LivePreviewSession(
            scheduler: scheduler,
            decode: { [weak self] request, cancel in
                guard let self, let reader = self.currentReader() else { return "" }
                let samples = reader(request.sampleRange)
                let token = WhisperEngine.CancelToken()
                cancel.onCancel { token.cancel() }
                let result = try await engine.transcribe(
                    TranscriptionRequest(
                        audio: PCMAudio(samples: samples),
                        modelPath: modelPath,
                        language: language,
                        initialPrompt: prompt,
                        threadCount: Self.threadCount,
                        audioContext: request.audioContext,
                        singleSegment: true
                    ),
                    cancel: token
                )
                return result.text
            },
            loadModel: { engine.preload(modelAt: modelPath) },
            unloadModel: { engine.unloadModelWhenIdle() },
            onSnapshot: onSnapshot
        )
    }

    /// Loads the preview model now, while the microphone opens. Never delays
    /// recording: ticks simply wait in whisper's queue until it has loaded.
    /// Unloaded again by the `stop()` that ends the dictation.
    public func preload() {
        session.prepare()
    }

    public func start(reader: @escaping SampleReader) {
        lock.lock()
        self.reader = reader
        lock.unlock()
        session.start()
    }

    /// Synchronous: cancels the decode in flight and freezes the preview.
    /// The pipeline calls it before the final pass and never waits on it.
    @discardableResult
    public func stop() -> LivePreviewSnapshot {
        lock.lock()
        reader = nil
        lock.unlock()
        return session.stop()
    }

    public func audioDidGrow(totalSamples: Int, levelDB: Double) {
        session.audioDidGrow(totalSamples: totalSamples, levelDB: levelDB)
    }

    private func currentReader() -> SampleReader? {
        lock.lock()
        defer { lock.unlock() }
        return reader
    }
}
