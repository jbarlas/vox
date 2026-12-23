import CryptoKit
import Foundation
import VoxKit

extension DiarizationModels {
    /// `install` over URLSession, with CryptoKit checksums.
    public func download(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await install(
            fetch: { source, destination in
                let (location, response) = try await URLSession.shared.download(from: source)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    try? FileManager.default.removeItem(at: location)
                    throw VoxError.model("HTTP \(http.statusCode)")
                }
                try FileManager.default.moveItem(at: location, to: destination)
            },
            sha256: { try Self.sha256(of: $0) },
            progress: progress
        )
    }

    /// Streams the file, so a large one isn't read into memory at once.
    @Sendable public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
