import Foundation

/// Speech recognition for a whole recording (whisper.cpp in VoxCore; a
/// fake in tests).
public protocol MeetingSpeechRecognizer: Sendable {
    /// - Parameter progress: 0...1, from any thread.
    func transcribe(
        samples: [Float],
        sampleRate: Double,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> TimedTranscript
}

/// Where a meeting transcription is: what a progress bar shows.
public enum MeetingProgress: Sendable, Equatable {
    case transcribing(Double)
    case findingSpeakers(Double)
    case merging

    /// One bar for the whole run. Recognition is by far the slower step.
    public var fraction: Double {
        switch self {
        case .transcribing(let value): return 0.8 * clamp(value)
        case .findingSpeakers(let value): return 0.8 + 0.18 * clamp(value)
        case .merging: return 0.98
        }
    }

    public var title: String {
        switch self {
        case .transcribing: return "Transcribing…"
        case .findingSpeakers: return "Finding speakers…"
        case .merging: return "Putting it together…"
        }
    }

    private func clamp(_ value: Double) -> Double { min(1, max(0, value)) }
}

/// Audio → speech recognition with word times → diarization → speaker
/// segments. Recognition and diarization run one after the other (both
/// want the machine); the transcript is the result that matters, so a
/// diarization failure falls back to one speaker with
/// `diarizationError` set rather than failing the run.
public struct MeetingTranscriber: Sendable {
    public struct Options: Sendable {
        public var speakerCount: Int?
        public var title: String?
        public var startedAt: Date?
        public var sourceFile: String?
        public var model: String?

        public init(speakerCount: Int? = nil, title: String? = nil, startedAt: Date? = nil, sourceFile: String? = nil, model: String? = nil) {
            self.speakerCount = speakerCount
            self.title = title
            self.startedAt = startedAt
            self.sourceFile = sourceFile
            self.model = model
        }
    }

    public let recognizer: MeetingSpeechRecognizer
    public let diarizer: Diarizer

    public init(recognizer: MeetingSpeechRecognizer, diarizer: Diarizer) {
        self.recognizer = recognizer
        self.diarizer = diarizer
    }

    public func transcribe(
        samples: [Float],
        sampleRate: Double,
        options: Options = Options(),
        progress: (@Sendable (MeetingProgress) -> Void)? = nil
    ) async throws -> SpeakerTranscript {
        let durationMs = sampleRate > 0 ? Int((Double(samples.count) / sampleRate * 1000).rounded()) : 0
        progress?(.transcribing(0))
        let transcript = try await recognizer.transcribe(samples: samples, sampleRate: sampleRate) {
            progress?(.transcribing($0))
        }
        try Task.checkCancellation()

        // One voice asked for, or nothing said: nothing to diarize.
        let single = options.speakerCount == 1 || transcript.segments.isEmpty
        let backend: Diarizer = single ? SingleSpeakerDiarizer() : diarizer
        progress?(.findingSpeakers(0))
        var turns: [SpeakerTurn]
        var diarizationError: String?
        do {
            turns = try await backend.diarize(
                DiarizationRequest(samples: samples, sampleRate: sampleRate, speakerCount: options.speakerCount)
            ) { progress?(.findingSpeakers($0)) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            diarizationError = (error as? VoxError).map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: ": ") }
                ?? "\(error)"
            turns = []
        }
        try Task.checkCancellation()

        progress?(.merging)
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        return SpeakerTranscript(
            title: options.title,
            startedAt: options.startedAt,
            durationMs: durationMs,
            sourceFile: options.sourceFile,
            language: transcript.language,
            engine: .init(model: options.model, diarizer: diarizationError == nil ? backend.name : "none"),
            speakers: merged.speakers,
            segments: merged.segments,
            diarizationError: diarizationError
        )
    }
}
