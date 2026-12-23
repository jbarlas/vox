import Foundation

/// The per-session words sidecar, `words/<session-id>.json`: every word of
/// the raw transcript (R)'s time and confidence, plus the exact
/// `initial_prompt` the dictation used. About 8 bytes a word and **no
/// transcript text**, so it lives as long as the session, with or without a
/// kept recording.
///
/// ```json
/// { "v": 1, "r_hash": "fnv1a64:…", "n": 3, "cs": [[0, 34], [5, 21], [-1, -1]],
///   "p": "base64 of n bytes (p×255)", "prompt": "Glossary: …", "prompt_terms": 37,
///   "prompt_truncated_at": 31 }
/// ```
/// - `cs[i]` is `[gap, duration]` in centiseconds for word i of
///   `WordDiff.words(R)`; the gap runs from the previous timed word's end
///   (or from the start of the audio). Every word of R has an entry: one
///   whisper's tokens didn't align to is the sentinel `[-1, -1]` with
///   p byte 255 ("unknown"), which readers skip (and a sighting's `min_p`
///   ignores).
/// - `prompt_terms`: how many terms were offered to the prompt;
///   `prompt_truncated_at`: how many made it in, present only when the
///   length cap dropped some.
/// - Valid only while `n == WordDiff.words(R).count` and `r_hash` matches R;
///   otherwise readers ignore it.
public struct WordsSidecar: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var v: Int
    public var rHash: String
    public var n: Int
    public var cs: [[Int]]

    /// `cs` entry for a word with no timing.
    public static let unknownTiming = [-1, -1]
    /// `p` byte for a word with no timing.
    public static let unknownConfidence: UInt8 = 255
    public var p: String
    public var prompt: String?
    public var promptTerms: Int?
    public var promptTruncatedAt: Int?

    public init(raw: String, words: [TimedWord], prompt: PromptBuilder.Prompt?) {
        let count = WordDiff.words(raw).count
        var byIndex = [TimedWord?](repeating: nil, count: count)
        for word in words where byIndex.indices.contains(word.wordIndex) { byIndex[word.wordIndex] = word }
        var cs: [[Int]] = []
        var bytes: [UInt8] = []
        var previousEnd = 0
        for word in byIndex {
            guard let word else {
                cs.append(Self.unknownTiming)
                bytes.append(Self.unknownConfidence)
                continue
            }
            let start = Self.centiseconds(word.t0Ms)
            let end = max(start, Self.centiseconds(word.t1Ms))
            cs.append([start - previousEnd, end - start])
            // A NaN would trap the conversion: store it as unknown.
            bytes.append(word.p.isFinite ? UInt8((min(max(word.p, 0), 1) * 255).rounded()) : Self.unknownConfidence)
            previousEnd = end
        }
        self.v = Self.currentVersion
        self.rHash = TranscriptHash.rHash(raw)
        self.n = count
        self.cs = cs
        self.p = Data(bytes).base64EncodedString()
        self.prompt = prompt?.text
        // An `.exact` prompt (a re-check variant) has no term bookkeeping:
        // nil, not a claim of zero terms.
        self.promptTerms = prompt.flatMap { $0.offeredTerms > 0 ? $0.offeredTerms : nil }
        self.promptTruncatedAt = prompt.flatMap { $0.isTruncated ? $0.includedTerms.count : nil }
    }

    private static func centiseconds(_ ms: Int) -> Int {
        Int((Double(ms) / 10).rounded())
    }

    /// Whether this sidecar describes exactly `raw`.
    public func matches(raw: String) -> Bool {
        v == Self.currentVersion && rHash == TranscriptHash.rHash(raw) && n == WordDiff.words(raw).count
            && cs.count == n && Data(base64Encoded: p)?.count == n
    }

    /// One entry per word of `WordDiff.words(raw)` (nil: no timing), or nil
    /// when the sidecar doesn't describe `raw` (R was replaced, or the file
    /// is from a different build).
    public func timedWords(for raw: String) -> [TimedWord?]? {
        guard matches(raw: raw), let bytes = Data(base64Encoded: p).map(Array.init) else { return nil }
        var result: [TimedWord?] = []
        var previousEnd = 0
        for (index, pair) in cs.enumerated() {
            // A real duration is never negative: [-1, -1] is the sentinel.
            guard pair.count == 2, pair[1] >= 0 else {
                result.append(nil)
                continue
            }
            let start = previousEnd + pair[0]
            let end = start + pair[1]
            result.append(TimedWord(wordIndex: index, t0Ms: start * 10, t1Ms: end * 10, p: Float(bytes[index]) / 255))
            previousEnd = end
        }
        return result
    }
}

/// What `OutputRouter.deliver` did with a finished dictation.
public struct DeliveryReceipt: Sendable, Equatable {
    /// The session history entry's id, set exactly when `persisted`.
    public var entryID: UUID?
    /// Whether the dictation went into `sessions.json`. False when history
    /// is off, the app is excluded from history, or the write failed. Only a
    /// persisted dictation gets anything filed under its id (a recording, a
    /// words sidecar, later vocabulary sightings).
    public var persisted: Bool
    /// What a `stdout` or `json` destination prints.
    public var output: String?

    public init(entryID: UUID?, persisted: Bool, output: String? = nil) {
        self.entryID = persisted ? entryID : nil
        self.persisted = persisted
        self.output = output
    }
}

extension VoxPaths {
    /// One words sidecar per session history entry (`WordsSidecar`).
    public var wordsDirectory: URL { supportDirectory.appendingPathComponent("words", isDirectory: true) }
}

/// Reads and writes words sidecars. The directory is created 0700 and every
/// file is written atomically at 0600. A sidecar lives and dies with its
/// session, and every write and delete happens inside `SessionHistory`'s
/// lock: written by `append(_:words:)` with its entry, deleted on trim and
/// clear, rewritten when the user replaces the original transcript. So a
/// clear or trim can never race a write and resurrect an erased session's
/// sidecar. `sweepOrphans` removes any left by an older binary that trimmed
/// history without knowing them.
public final class WordsStore: @unchecked Sendable {
    public let paths: VoxPaths
    public init(paths: VoxPaths) {
        self.paths = paths
    }

    public var directory: URL { paths.wordsDirectory }

    public func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }

    public func write(_ sidecar: WordsSidecar, id: UUID) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let data = try VoxJSON.encoder().encode(sidecar)
        let target = url(for: id)
        let temporary = directory.appendingPathComponent(".\(id.uuidString.lowercased()).\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw VoxError(code: .internalError, message: "Could not write the words file")
        }
        guard rename(temporary.path, target.path) == 0 else {
            try? fileManager.removeItem(at: temporary)
            throw VoxError(code: .internalError, message: "Could not move the words file into place")
        }
    }

    public func read(id: UUID) -> WordsSidecar? {
        guard let data = try? Data(contentsOf: url(for: id)) else { return nil }
        return try? VoxJSON.decoder().decode(WordsSidecar.self, from: data)
    }

    /// The session's word times, or nil when there is no sidecar or it
    /// doesn't describe `raw`.
    public func timedWords(id: UUID, raw: String) -> [TimedWord?]? {
        read(id: id)?.timedWords(for: raw)
    }

    public func delete<S: Sequence>(_ ids: S) where S.Element == UUID {
        for id in ids { try? FileManager.default.removeItem(at: url(for: id)) }
    }

    public func deleteAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Ids with a sidecar on disk.
    public func ids() -> Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.compactMap { name in
            name.hasSuffix(".json") ? UUID(uuidString: String(name.dropLast(5))) : nil
        })
    }

    /// Deletes sidecars with no entry in `sessions`, and leftover
    /// temporary files. `sessions == nil` (history unreadable, or a corrupt
    /// history set aside) deletes nothing. Call it through
    /// `SessionHistory.sweepOrphanWords()`, which holds the history lock so
    /// no entry can be appended between reading `sessions` and the sweep.
    /// Returns how many files went.
    @discardableResult
    public func sweepOrphans(sessions: Set<UUID>?) -> Int {
        guard let sessions else { return 0 }
        let fileManager = FileManager.default
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed = 0
        for name in names {
            let isTemporary = name.hasPrefix(".") && name.hasSuffix(".tmp")
            let id = name.hasSuffix(".json") ? UUID(uuidString: String(name.dropLast(5))) : nil
            guard isTemporary || id.map({ !sessions.contains($0) }) == true else { continue }
            if (try? fileManager.removeItem(at: directory.appendingPathComponent(name))) != nil { removed += 1 }
        }
        return removed
    }
}
