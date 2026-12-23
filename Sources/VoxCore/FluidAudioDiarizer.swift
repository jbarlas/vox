#if VOX_FLUIDAUDIO
import CoreML
import FluidAudio
import Foundation
import VoxKit

/// FluidAudio's offline diarizer (pyannote community-1 on CoreML).
///
/// Loads the models only from `DiarizationModels.directory`, with
/// `MLModel(contentsOf:)`: FluidAudio's own `prepareModels()` and
/// `OfflineDiarizerModels.load` download from Hugging Face when a file is
/// missing, and Vox never downloads models on its own.
public struct FluidAudioDiarizer: VoxKit.Diarizer {
    static let backendName = "fluidaudio"
    public let models: DiarizationModels

    public init(models: DiarizationModels) {
        self.models = models
    }

    public var name: String { Self.backendName }

    public func diarize(_ request: DiarizationRequest, progress: (@Sendable (Double) -> Void)?) async throws -> [SpeakerTurn] {
        guard models.isInstalled else { throw models.notInstalledError }
        // A macOS 14 Core ML (BNNS) bug crashes this pipeline outright
        // (FluidAudio #878, fixed in macOS 15). A crash would take the
        // transcript with it; one speaker is the safe answer there.
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 14 {
            throw VoxError.model(
                "Speaker detection needs macOS 15 or later, so this transcript has one speaker",
                detail: "A Core ML bug in macOS 14 crashes it (FluidAudio issue #878)."
            )
        }
        var config = OfflineDiarizerConfig.default
        if let count = request.speakerCount, count > 0 {
            config = config.withSpeakers(exactly: count)
        }
        guard request.sampleRate == Double(config.segmentation.sampleRate) else {
            throw VoxError(code: .audio, message: "Speaker detection needs \(config.segmentation.sampleRate) Hz audio", detail: "Got \(request.sampleRate) Hz.")
        }
        // FluidAudio mirrors every debug line to stderr in debug builds;
        // keep it in the unified log unless asked (`vox meeting -v`).
        AppLogger.mirrorsToConsole = MeetingDiarizers.verboseLogging
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: try loadModels())
        let result = try await manager.process(audio: request.samples) { done, total in
            progress?(total > 0 ? Double(done) / Double(total) : 0)
        }
        progress?(1)
        return result.segments.map {
            SpeakerTurn(
                speaker: $0.speakerId,
                startMs: Int((Double($0.startTimeSeconds) * 1000).rounded()),
                endMs: Int((Double($0.endTimeSeconds) * 1000).rounded())
            )
        }
    }

    private func loadModels() throws -> OfflineDiarizerModels {
        func model(_ file: String, units: MLComputeUnits) throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            return try MLModel(contentsOf: models.url(file), configuration: configuration)
        }
        return OfflineDiarizerModels(
            segmentationModel: try model("Segmentation.mlmodelc", units: .all),
            // FluidAudio runs FBank on the CPU too: it is faster there.
            fbankModel: try model("FBank.mlmodelc", units: .cpuOnly),
            embeddingModel: try model("Embedding.mlmodelc", units: .all),
            pldaRhoModel: try model("PldaRho.mlmodelc", units: .all),
            pldaPsi: try Self.pldaPsi(from: models.url("plda-parameters.json")),
            compilationDuration: 0
        )
    }

    /// `tensors.psi.data_base64`: little-endian Float32s, as FluidAudio
    /// reads the same file.
    static func pldaPsi(from url: URL) throws -> [Double] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        guard
            let tensors = root?["tensors"] as? [String: Any],
            let psi = tensors["psi"] as? [String: Any],
            let base64 = psi["data_base64"] as? String,
            let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]),
            data.count >= MemoryLayout<Float>.size
        else {
            throw VoxError.model("The speaker detection models are damaged", detail: "\(url.path) has no PLDA psi tensor.")
        }
        var floats = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        _ = floats.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return floats.map(Double.init)
    }
}
#endif
