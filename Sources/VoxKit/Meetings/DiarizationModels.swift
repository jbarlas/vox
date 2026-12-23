import Foundation

/// The speaker-detection (diarization) models: FluidAudio's offline
/// pipeline (pyannote community-1, converted to CoreML by Fluid
/// Inference), CC-BY-4.0. Downloaded only when the user asks
/// (`vox meeting models download`, or Download in the Meetings pane, which
/// shows the size first), pinned to one Hugging Face revision, and checked
/// file by file against SHA-256 before anything is moved into place.
public struct DiarizationModels: Sendable {
    public struct File: Sendable, Equatable {
        /// Relative to the repository root and to `directory`.
        public var path: String
        public var bytes: Int64
        public var sha256: String
    }

    public static let repository = "FluidInference/speaker-diarization-coreml"
    /// The Hugging Face commit every file below was hashed at.
    public static let revision = "7eab74f3463c736418d0eb10296261ae581146c9"
    public static let license = "CC-BY-4.0"
    /// Where the credits link: the converted models, the upstream model
    /// card, and the license.
    public static let repositoryURL = URL(string: "https://huggingface.co/\(repository)")!
    public static let upstreamURL = URL(string: "https://huggingface.co/pyannote/speaker-diarization-community-1")!
    public static let licenseURL = URL(string: "https://creativecommons.org/licenses/by/4.0/")!
    public static let attribution = """
        Speaker detection uses pyannote's speaker-diarization-community-1 (with WeSpeaker \
        embeddings and BUT Speech@FIT PLDA parameters), converted to Core ML by Fluid \
        Inference (https://huggingface.co/FluidInference/speaker-diarization-coreml), \
        under CC-BY-4.0 (https://creativecommons.org/licenses/by/4.0/). \
        The files are modified (Core ML) conversions.
        """

    /// Only what the offline pipeline loads, plus the license and notice
    /// that must travel with the weights.
    public static let files: [File] = [
        .init(path: "Segmentation.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "64265f8e7ad41a5f68d630c15288c2499cca5892ad49e20096819cdeac004cdb"),
        .init(path: "Segmentation.mlmodelc/coremldata.bin", bytes: 812, sha256: "ea51481b8bd3e496ad3cf16f066ddaa37f20e8772eaac76b3393c28de20e06bc"),
        .init(path: "Segmentation.mlmodelc/metadata.json", bytes: 3410, sha256: "88dbf0b07208fe142e1729c2b4c974ad3599fcb2ae5d5f18fce782b225384124"),
        .init(path: "Segmentation.mlmodelc/model.mil", bytes: 43063, sha256: "d37e4ce30b406a6b34f765f769b9baed3178cc0c2b2e299c641daa43a052dd3f"),
        .init(path: "Segmentation.mlmodelc/weights/weight.bin", bytes: 5959360, sha256: "c3189a64946c75bc24fcb98afe89ad78c52bdbadfdf65e857fb1b81e2cc9fbb2"),
        .init(path: "FBank.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "0e8bd3a8b82ac123580989f490e4d9245127c535857630b543311268accc3f0a"),
        .init(path: "FBank.mlmodelc/coremldata.bin", bytes: 853, sha256: "57ac436bb0671cbb5527a339134d695f752eb77f7a18966b93c6835335595759"),
        .init(path: "FBank.mlmodelc/metadata.json", bytes: 3409, sha256: "2623785f5d186893b82d01e84aa33a7704ef763c3309e02055f22dc9d871ce9a"),
        .init(path: "FBank.mlmodelc/model.mil", bytes: 15667, sha256: "27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed"),
        .init(path: "FBank.mlmodelc/weights/weight.bin", bytes: 1776896, sha256: "9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36"),
        .init(path: "Embedding.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "8d6706436639b53830b4dbe8aaf9c9a843f7f582d63e16f3cb8bb7c6ccd58682"),
        .init(path: "Embedding.mlmodelc/coremldata.bin", bytes: 704, sha256: "4a705bac27d151d9642f37609296042a15602a42253039e0921dc9e75da7e004"),
        .init(path: "Embedding.mlmodelc/metadata.json", bytes: 2818, sha256: "1854371eb6b438fb8aeac96afb45c999af7902581c06afdfcd7ff3cb1ce66be5"),
        .init(path: "Embedding.mlmodelc/model.mil", bytes: 78432, sha256: "22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3"),
        .init(path: "Embedding.mlmodelc/weights/weight.bin", bytes: 13412288, sha256: "99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b"),
        .init(path: "PldaRho.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "8940ea6044dbcbefa22da8cc41e0b485e1fb5ed89aecaf37c6e0c483a97ddcd7"),
        .init(path: "PldaRho.mlmodelc/coremldata.bin", bytes: 763, sha256: "4d9741477f721c79b09fcdfe455110c4b7d4272e2de3496bf1729d966d3ee418"),
        .init(path: "PldaRho.mlmodelc/metadata.json", bytes: 2749, sha256: "b314cf25a93e46b4076883a6f5a2f8848b73c3851bd9d36074d067f35a1c7945"),
        .init(path: "PldaRho.mlmodelc/model.mil", bytes: 7613, sha256: "83aee2e5310d19b5f202aea97d07a0e12102556d1b32ef3ed08b36f7f9725041"),
        .init(path: "PldaRho.mlmodelc/weights/weight.bin", bytes: 200192, sha256: "80f7d229202636d372428c90596f11a91545f07da77259f07153aaf225914a36"),
        .init(path: "LICENSE", bytes: 19759, sha256: "736763bf08829e36266b8a3bebcc041ac68575424e976490671a7e6b43a525cf"),
        .init(path: "NOTICE.md", bytes: 4247, sha256: "d8e53d399c5345cabc4763732ba096e7e18ff42c861d57b73edb73b0c9ce9356"),
        .init(path: "plda-parameters.json", bytes: 89416, sha256: "38ee28d4269c076cef254ee760bbd811f0738a92e0f01f9699ad372828c5de8f"),
    ]

    /// The models themselves (what `FluidAudioDiarizer` loads).
    public static let requiredFiles = [
        "Segmentation.mlmodelc", "FBank.mlmodelc", "Embedding.mlmodelc", "PldaRho.mlmodelc", "plda-parameters.json",
    ]

    public static var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    /// "21.7 MB", for the confirmation before downloading.
    public static var sizeDescription: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: totalBytes)
    }

    public static func downloadURL(for file: File) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.path)")!
    }

    public let directory: URL

    public init(paths: VoxPaths) {
        directory = paths.modelsDirectory
            .appendingPathComponent("diarization", isDirectory: true)
            .appendingPathComponent("speaker-diarization-coreml", isDirectory: true)
    }

    public init(directory: URL) {
        self.directory = directory
    }

    public func url(_ path: String) -> URL {
        directory.appendingPathComponent(path)
    }

    /// Written last by `install`, holding the revision: a folder without
    /// it (an interrupted copy, a hand-made one) doesn't count as installed.
    var markerURL: URL { url(".vox-revision") }

    public var missingFiles: [String] {
        Self.requiredFiles.filter { !FileManager.default.fileExists(atPath: url($0).path) }
    }

    public var isInstalled: Bool {
        missingFiles.isEmpty
            && (try? String(contentsOf: markerURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == Self.revision
    }

    /// Why a meeting got one speaker when the models aren't there.
    public var notInstalledError: VoxError {
        VoxError.model(
            "Speaker detection isn't installed, so this transcript has one speaker",
            detail: "Download it (\(Self.sizeDescription)) with `vox meeting models download` or in the Meetings pane."
        )
    }

    /// Downloads every file into a staging folder next to `directory`,
    /// checks each one's size and SHA-256, then swaps the folder into place.
    /// A failure leaves any installed models as they were.
    /// - Parameters:
    ///   - fetch: downloads a URL to a local file (URLSession in VoxCore).
    ///   - sha256: hex digest of a file (CryptoKit in VoxCore).
    ///   - progress: bytes done / total, 0...1.
    public func install(
        fetch: @Sendable (URL, URL) async throws -> Void,
        sha256: @Sendable (URL) throws -> String,
        files: [File] = DiarizationModels.files,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let fileManager = FileManager.default
        let parent = directory.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        let total = max(1, files.reduce(0) { $0 + $1.bytes })
        var done: Int64 = 0
        progress?(0)
        for file in files {
            try Task.checkCancellation()
            let destination = staging.appendingPathComponent(file.path)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let source = Self.downloadURL(for: file)
            do {
                try await fetch(source, destination)
            } catch {
                throw VoxError.model("Couldn't download speaker detection", detail: "\(source.absoluteString): \(error.localizedDescription)")
            }
            let size = (try? fileManager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? -1
            let digest = try sha256(destination)
            guard size == file.bytes, digest.lowercased() == file.sha256 else {
                throw VoxError.model(
                    "A speaker detection file didn't match its checksum",
                    detail: "\(file.path): expected \(file.bytes) bytes, sha256 \(file.sha256); got \(size) bytes, sha256 \(digest)."
                )
            }
            done += file.bytes
            progress?(Double(done) / Double(total))
        }
        try Self.revision.write(to: staging.appendingPathComponent(".vox-revision"), atomically: true, encoding: .utf8)
        if fileManager.fileExists(atPath: directory.path) {
            _ = try fileManager.replaceItemAt(directory, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: directory)
        }
    }

    public func remove() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw VoxError.model("Couldn't remove speaker detection", detail: error.localizedDescription)
        }
    }
}
