import Foundation

/// An append-only JSONL log (TECH-DESIGN §3.4, review N1):
/// `corrections.jsonl`, `decisions.jsonl`.
///
/// - One JSON object per line, appended under the log's own lock
///   (`StoreLock`), generation-checked against `EraseGeneration`, at 0600.
/// - A line that doesn't decode (a newer Vox's event, a hand edit, a line a
///   crash cut short) is kept verbatim, through appends and rotations alike.
/// - Rotation keeps the newest lines and is a full rewrite under the lock
///   (`SecureFile.writeAtomically`), never a truncate-in-place.
/// - Reads take no lock. A torn last line reads as an unknown line.
public struct JSONLLog<Entry: Codable> {
    public let file: URL
    public let lockFile: URL
    public let generation: EraseGeneration
    /// The erase scopes this store's data derives from; a write is dropped
    /// if any of them was erased after it began.
    public let eraseScopes: Set<EraseScope>

    public init(file: URL, lockFile: URL, paths: VoxPaths, eraseScopes: Set<EraseScope> = [.history]) {
        self.file = file
        self.lockFile = lockFile
        self.generation = EraseGeneration(paths: paths)
        self.eraseScopes = eraseScopes
    }

    public struct Contents {
        /// The lines that decoded, oldest first.
        public var entries: [Entry]
        /// The lines that didn't, verbatim, oldest first.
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
            if let entry = try? decoder.decode(Entry.self, from: Data(line.utf8)) {
                contents.entries.append(entry)
            } else {
                contents.unknownLines.append(line)
            }
        }
        return contents
    }

    /// The entries that decode, oldest first; none for a missing file.
    public func entries() -> [Entry] {
        (try? read().entries) ?? []
    }

    /// Appends `entry` as one line.
    ///
    /// - Parameters:
    ///   - begunAt: `EraseGeneration.capture()` as captured when the work
    ///     behind this event began. If an erase ran since, nothing is written.
    ///   - maxLines: rotate to the newest `maxLines` lines, in the same lock
    ///     scope, when the append takes the log past it.
    @discardableResult
    public func append(_ entry: Entry, begunAt: EraseStamp, maxLines: Int? = nil) throws -> StoreWriteOutcome<Void> {
        var line = try VoxJSON.encoder().encode(entry)
        line.append(0x0A)
        // Before the lock: `FileLock` would otherwise create the directory
        // with default permissions to hold the lock file.
        try SecureFile.createDirectory(at: file.deletingLastPathComponent())
        return try StoreLock.withLock(at: lockFile) {
            guard generation.permitsWrite(begunAt: begunAt, scopes: eraseScopes) else { return .droppedAfterErase }
            // A crash mid-append can leave a last line without its newline;
            // start a new line rather than glue this event onto it.
            if try endsWithoutNewline() { line.insert(0x0A, at: 0) }
            try SecureFile.append(line, to: file)
            if let maxLines { _ = try rotateLocked(keepingNewest: maxLines) }
            return .written(())
        }
    }

    /// Keeps the newest `keepingNewest` lines (known or not, verbatim) by
    /// rewriting the file under its lock. Returns how many lines went.
    @discardableResult
    public func rotate(keepingNewest: Int) throws -> Int {
        guard FileManager.default.fileExists(atPath: file.path) else { return 0 }
        return try StoreLock.withLock(at: lockFile) { try rotateLocked(keepingNewest: keepingNewest) }
    }

    private func rotateLocked(keepingNewest limit: Int) throws -> Int {
        let lines = try readLines()
        let keep = max(0, limit)
        guard lines.count > keep else { return 0 }
        let kept = lines.suffix(keep)
        let text = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
        try SecureFile.writeAtomically(Data(text.utf8), to: file)
        return lines.count - kept.count
    }

    private func readLines() throws -> [String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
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
