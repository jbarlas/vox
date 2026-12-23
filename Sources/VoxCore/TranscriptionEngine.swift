import Foundation
import VoxKit

public struct TranscriptSegment: Sendable, Equatable {
    public let text: String
    public let startMs: Int
    public let endMs: Int

    public init(text: String, startMs: Int, endMs: Int) {
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
    }
}

public struct TranscriptionResult: Sendable, Equatable {
    public let text: String
    public let segments: [TranscriptSegment]
    /// Detected language, or the pinned one when config forced it.
    public let language: String?
    /// Per-word times and confidences for `text`'s words
    /// (`WordDiff.words(text)`), from token-level timestamps. `nil` when
    /// the engine doesn't report tokens.
    public let words: [TimedWord]?

    public init(text: String, segments: [TranscriptSegment], language: String?, words: [TimedWord]? = nil) {
        self.text = text
        self.segments = segments
        self.language = language
        self.words = words
    }
}

public struct TranscriptionRequest: Sendable {
    public var audio: PCMAudio
    public var modelPath: URL
    /// `nil` asks the engine to auto-detect.
    public var language: String?
    /// Vocabulary biasing, from `VocabInjector`.
    public var initialPrompt: String?
    public var threadCount: Int
    /// whisper.cpp `audio_ctx`: encode only this many frames (1500 = 30 s)
    /// instead of a padded 30 s window. `nil` is the full window. The live
    /// preview trims it to the chunk; the final pass never does.
    public var audioContext: Int?
    /// One segment, no timestamps: the live preview's short chunks.
    public var singleSegment: Bool
    /// 0...1 as whisper.cpp works through the audio, from its thread.
    /// `nil` (dictation, the live preview) installs no callback at all.
    public var progress: (@Sendable (Double) -> Void)?

    public init(
        audio: PCMAudio,
        modelPath: URL,
        language: String?,
        initialPrompt: String?,
        threadCount: Int = TranscriptionRequest.defaultThreadCount,
        audioContext: Int? = nil,
        singleSegment: Bool = false,
        progress: (@Sendable (Double) -> Void)? = nil
    ) {
        self.audio = audio
        self.modelPath = modelPath
        self.language = language
        self.initialPrompt = initialPrompt
        self.threadCount = threadCount
        self.audioContext = audioContext
        self.singleSegment = singleSegment
        self.progress = progress
    }

    /// Leaves a core for the UI/OS; whisper.cpp gains little past 8 threads.
    public static var defaultThreadCount: Int {
        max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 1))
    }
}

/// The seam that keeps a second engine (Core ML, MLX, a cloud API) addable
/// without touching the pipeline. Only whisper.cpp ships in v1.
public protocol TranscriptionEngine: Sendable {
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult
}
