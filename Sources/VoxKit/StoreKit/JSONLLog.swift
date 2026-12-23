import Foundation

/// An append-only JSONL log (TECH-DESIGN §3.4, review N1):
/// `corrections.jsonl`, `decisions.jsonl`.
///
/// - One JSON object per line, appended under the log's own lock
///   (`StoreLock`), generation-checked against `EraseGeneration`, at 0600.
///   An append first finishes any erase a crash interrupted.
/// - A line that doesn't decode (a newer Vox's event, a hand edit, a line a
///   crash cut short) is kept byte for byte, through appends and rotations.
/// - **Always bounded.** Every log has a cap (`maxLines`, default
///   `defaultMaxLines`). An append that takes it past the cap rotates it down
///   to `rotationTarget` (80% of the cap) in the same lock scope, so a log at
///   its cap isn't rewritten on every append.
/// - Rotation keeps the newest lines and is a full rewrite under the lock
///   (`SecureFile.writeAtomically`), never a truncate-in-place.
/// - Never writes through a symbolic link (the log file, or any directory
///   below the support directory).
/// - Reads take no lock. A torn last line reads as an unknown line.
public struct JSONLLog<Entry: Codable> {
    /// TECH-DESIGN §3.3: `decisions.jsonl` keeps the newest 2,000 lines.
    public static var defaultMaxLines: Int { 2_000 }

    public let paths: VoxPaths
    public let file: URL
    public let lockFile: URL
    public let generation: EraseGeneration
    /// The erase scopes this store's data derives from; a write is dropped
    /// if any of them was erased after it began.
    public let eraseScopes: Set<EraseScope>
    /// The most lines the log holds (at least 1).
    public let maxLines: Int

    public init(
        file: URL, lockFile: URL, paths: VoxPaths,
        maxLines: Int = JSONLLog.defaultMaxLines, eraseScopes: Set<EraseScope> = [.history]
    ) {
        self.paths = paths
        self.file = file
        self.lockFile = lockFile
        self.generation = EraseGeneration(paths: paths)
        self.eraseScopes = eraseScopes
        self.maxLines = max(1, maxLines)
    }

    /// How many lines an over-cap append rotates down to.
    public var rotationTarget: Int { max(1, maxLines * 4 / 5) }

    public struct Contents {
        /// The lines that decoded, oldest first.
        public var entries: [Entry]
        /// The lines that didn't, oldest first (invalid UTF-8 shown as U+FFFD
        /// here; the file keeps the original bytes).
        public var unknownLines: [String]
        /// Every non-empty line.
        public var lineCount: Int
    }

    /// The log's contents; empty for a missing file.
    public func read() throws -> Contents {
        let lines = try readLines()
        let decoder = VoxJSON.decoder()
        var contents = Contents(entries: [], unknownLines: [], lineCount: lines.count)
        for line in lines {
            if let entry = try? decoder.decode(Entry.self, from: line) {
                contents.entries.append(entry)
            } else {
                contents.unknownLines.append(String(decoding: line, as: UTF8.self))
            }
        }
        return contents
    }

    /// The entries that decode, oldest first; none for a missing file.
    public func entries() -> [Entry] {
        (try? read().entries) ?? []
    }

    /// Appends `entry` as one line, then rotates if the log is past `maxLines`.
    ///
    /// - Parameter begunAt: `EraseGeneration.capture()` as captured when the
    ///   work behind this event began. If an erase ran since, nothing is written.
    @discardableResult
    public func append(_ entry: Entry, begunAt: EraseStamp) throws -> StoreWriteOutcome<Void> {
        var line = try VoxJSON.encoder().encode(entry)
        line.append(0x0A)
        // Holding no lock yet: finish an erase a crash interrupted.
        _ = try? PrivateDataEraser(paths: paths).resumePending()
        let directory = file.deletingLastPathComponent()
        try SecureFile.requireNoSymlinks(below: paths.supportDirectory, to: directory)
        // Before the lock: `FileLock` would otherwise create the directory
        // with default permissions to hold the lock file.
        try SecureFile.createDirectory(at: directory)
        return try StoreLock.withLock(at: lockFile) {
            guard generation.permitsWrite(begunAt: begunAt, scopes: eraseScopes) else { return .droppedAfterErase }
            // A crash mid-append can leave a last line without its newline;
            // start a new line rather than glue this event onto it.
            if try endsWithoutNewline() { line.insert(0x0A, at: 0) }
            try SecureFile.append(line, to: file)
            if try readLines().count > maxLines { _ = try rotateLocked(keepingNewest: rotationTarget) }
            return .written(())
        }
    }

    /// Keeps the newest `keepingNewest` lines (known or not, byte for byte)
    /// by rewriting the file under its lock. Returns how many lines went.
    @discardableResult
    public func rotate(keepingNewest: Int) throws -> Int {
        guard FileManager.default.fileExists(atPath: file.path) else { return 0 }
        try SecureFile.requireNoSymlinks(below: paths.supportDirectory, to: file.deletingLastPathComponent())
        return try StoreLock.withLock(at: lockFile) { try rotateLocked(keepingNewest: keepingNewest) }
    }

    private func rotateLocked(keepingNewest limit: Int) throws -> Int {
        let lines = try readLines()
        let keep = max(0, limit)
        guard lines.count > keep else { return 0 }
        let kept = lines.suffix(keep)
        var data = Data()
        for line in kept {
            data.append(line)
            data.append(0x0A)
        }
        try SecureFile.requireNoSymlinks(below: paths.supportDirectory, to: file)
        try SecureFile.writeAtomically(data, to: file)
        return lines.count - kept.count
    }

    /// The non-blank lines, as raw bytes.
    private func readLines() throws -> [Data] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        return data.split(separator: 0x0A, omittingEmptySubsequences: true)
            .map { Data($0) }
            .filter { line in line.contains { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D } }
    }

    private func endsWithoutNewline() throws -> Bool {
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return false }
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0 else { return false }
        try handle.seek(toOffset: size - 1)
        return try handle.read(upToCount: 1) != Data([0x0A])
    }
}
