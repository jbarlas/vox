import Foundation

/// One stretch of audio attributed to one voice ("who spoke when").
public struct SpeakerTurn: Sendable, Equatable {
    /// The backend's own identifier for the voice ("0", "SPEAKER_01", …).
    /// Only equality matters: the merge renumbers voices "S1", "S2", … in
    /// order of first speech.
    public var speaker: String
    public var startMs: Int
    public var endMs: Int

    public init(speaker: String, startMs: Int, endMs: Int) {
        self.speaker = speaker
        self.startMs = startMs
        self.endMs = endMs
    }
}

public struct DiarizationRequest: Sendable {
    /// Mono samples.
    public var samples: [Float]
    public var sampleRate: Double
    /// The number of voices, when the user knows it. A backend that can't
    /// be told the count treats it as a hint or ignores it.
    public var speakerCount: Int?

    public init(samples: [Float], sampleRate: Double, speakerCount: Int? = nil) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.speakerCount = speakerCount
    }
}

/// Speaker diarization behind a seam, so the backend can be swapped
/// (FluidAudio on the Mac today; sherpa-onnx or a channel split later)
/// without touching the merge, the renderers, the CLI or the app.
public protocol Diarizer: Sendable {
    /// Recorded in `SpeakerTranscript.Engine.diarizer`.
    var name: String { get }
    /// - Parameter progress: 0...1, from any thread.
    func diarize(
        _ request: DiarizationRequest,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [SpeakerTurn]
}

/// No diarization: the whole recording is one voice. Used for
/// `--speakers 1`, and when no diarization backend is available.
public struct SingleSpeakerDiarizer: Diarizer {
    public init() {}
    public var name: String { "none" }
    public func diarize(_ request: DiarizationRequest, progress: (@Sendable (Double) -> Void)?) async throws -> [SpeakerTurn] {
        progress?(1)
        let ms = request.sampleRate > 0 ? Int(Double(request.samples.count) / request.sampleRate * 1000) : 0
        return [SpeakerTurn(speaker: "0", startMs: 0, endMs: ms)]
    }
}
