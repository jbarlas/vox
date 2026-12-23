import Foundation

/// `r_hash`: identifies the exact text of a raw transcript (R) without
/// storing it, so data keyed to R's words (the words sidecar, later
/// vocabulary sightings) can tell when R has changed under it.
///
/// Not a security boundary, only a change detector: FNV-1a 64 over R's
/// UTF-8, which keeps VoxKit free of CryptoKit (it builds on Linux).
public enum TranscriptHash {
    /// `"fnv1a64:<16 hex digits>"` of `text`'s UTF-8 bytes.
    public static func rHash(_ text: String) -> String {
        let hex = String(fnv1a64(Array(text.utf8)), radix: 16)
        return "fnv1a64:" + String(repeating: "0", count: 16 - hex.count) + hex
    }

    static func fnv1a64(_ bytes: [UInt8]) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}
