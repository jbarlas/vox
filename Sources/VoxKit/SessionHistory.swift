import Foundation

/// One dictation attempt, successful or not. Every field beyond the
/// originals (`id`, `transcript`, `mode`, `model`, `createdAt`) is Optional
/// so an entry written before that field existed still decodes — a missing
/// key just becomes `nil`, never a corrupt/dropped history file.
public struct SessionEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var startedAt: Date?
    public var finishedAt: Date?
    /// Mode output — what actually got copied/pasted. Empty on failure.
    public var transcript: String
    /// Pre-mode whisper.cpp output, kept alongside `transcript` so this log
    /// can double as a correction/training dataset later.
    public var rawTranscript: String?
    public var mode: String
    public var modeKind: ModeDefinition.Kind?
    public var model: String
    /// Set only when `modeKind == .llm`.
    public var llmModel: String?
    public var language: String?
    public var stopReason: StopReason?
    public var durationMs: Int?
    public var audioDurationMs: Int?
    public var timings: RecordTimings?
    /// `nil` for entries logged before failures were tracked at all — those
    /// were only ever written on success, so treat `nil` as success too.
    public var success: Bool?
    public var errorCode: VoxErrorCode?
    public var errorMessage: String?
    public var createdAt: Date
    /// Set when the user replaced `rawTranscript` with a re-transcription
    /// of the kept recording: the model that produced it, and when.
    /// `transcript` (what was pasted at the time) is never rewritten.
    public var retranscribedWith: String? = nil
    public var retranscribedAt: Date? = nil
    /// Why the dictation skipped work (see `DictationSkipReason`); `nil`
    /// when everything ran, and on entries from before it was recorded.
    public var skipReason: DictationSkipReason? = nil
    /// Set when the mode failed (`success == false` with text): what was
    /// delivered instead — the local cleanup, or the raw transcript. `nil`
    /// on an entry from before the cleanup fallback means raw.
    public var fallback: ModeFallback? = nil

    public init(
        id: UUID = UUID(),
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        transcript: String,
        rawTranscript: String? = nil,
        mode: String,
        modeKind: ModeDefinition.Kind? = nil,
        model: String,
        llmModel: String? = nil,
        language: String? = nil,
        stopReason: StopReason? = nil,
        durationMs: Int? = nil,
        audioDurationMs: Int? = nil,
        timings: RecordTimings? = nil,
        success: Bool? = true,
        errorCode: VoxErrorCode? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.transcript = transcript
        self.rawTranscript = rawTranscript
        self.mode = mode
        self.modeKind = modeKind
        self.model = model
        self.llmModel = llmModel
        self.language = language
        self.stopReason = stopReason
        self.durationMs = durationMs
        self.audioDurationMs = audioDurationMs
        self.timings = timings
        self.success = success
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.createdAt = createdAt
    }

    /// Built straight from a finished `RecordResult` — every debugging/
    /// fine-tuning-relevant field the pipeline already computed.
    public init(result: RecordResult) {
        self.init(
            startedAt: result.startedAt,
            finishedAt: result.finishedAt,
            transcript: result.transcript,
            rawTranscript: result.rawTranscript,
            mode: result.mode,
            modeKind: result.modeKind,
            model: result.model,
            llmModel: result.llmModel,
            language: result.language,
            stopReason: result.stopReason,
            durationMs: result.durationMs,
            audioDurationMs: result.audioDurationMs,
            timings: result.timings,
            success: result.modeError == nil,
            errorCode: result.modeError?.code,
            errorMessage: result.modeError?.message,
            createdAt: result.finishedAt
        )
        skipReason = result.skipReason
        fallback = result.fallback
    }

    /// A dictation that never produced a `RecordResult` at all.
    public init(
        startedAt: Date,
        mode: String,
        model: String,
        error: VoxError
    ) {
        self.init(
            startedAt: startedAt,
            finishedAt: Date(),
            transcript: "",
            mode: mode,
            model: model,
            success: false,
            errorCode: error.code,
            errorMessage: error.message
        )
    }
}

/// A user-clearable log of past transcripts, for recovering a lost clipboard
/// paste and for reviewing/correcting past output. Unbounded by default
/// (`limit == nil`); set `output.session_history_limit` to cap it.
///
/// An entry's kept recording (`RecordingStore`) goes with it: trimmed past
/// the limit, removed, or cleared, its audio is deleted too.
public final class SessionHistory {
    private let paths: VoxPaths
    /// The most entries kept; `nil` keeps every entry.
    public let limit: Int?
    private let lock = NSLock()
    private let recordings: RecordingStore
    /// Each entry's words sidecar: written, trimmed, cleared and rewritten
    /// only inside this class's lock (see `WordsStore`).
    private let words: WordsStore
    /// Set when this instance's last `append` found `sessions.json`
    /// unreadable, moved it here and started a new history (the CLI says so
    /// once, on stderr).
    public private(set) var lastSetAside: URL?

    public init(paths: VoxPaths = VoxPaths(), limit: Int? = OutputConfig.default.sessionHistoryLimit) {
        self.paths = paths
        self.limit = limit.map { max(1, $0) }
        self.recordings = RecordingStore(paths: paths)
        self.words = WordsStore(paths: paths)
    }

    public func entries() throws -> [SessionEntry] {
        lock.lock()
        defer { lock.unlock() }
        return try loadLocked()
    }

    /// Newest first, trimmed to `limit`. `words`, when given, is filed
    /// under the entry in the same critical section, so a concurrent clear
    /// or trim can't leave a sidecar behind for an erased entry. A failed
    /// sidecar write never fails the append.
    public func append(_ entry: SessionEntry, words sidecar: WordsSidecar? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        // Cross-process too: a hotkey dictation in the app and a `vox record`
        // finishing together would otherwise both read the same array and the
        // later write would drop the other's entry.
        try FileLock.withLock(at: paths.sessionsLockFile) {
            lastSetAside = nil
            var entries = try loadForWritingLocked()
            entries.insert(entry, at: 0)
            var dropped: [UUID] = []
            if let limit, entries.count > limit {
                dropped = entries.dropFirst(limit).map(\.id)
                entries = Array(entries.prefix(limit))
            }
            try writeLocked(entries)
            if let sidecar { try? words.write(sidecar, id: entry.id) }
            recordings.delete(dropped)
            words.delete(dropped)
        }
    }

    /// Clears the history and deletes every kept recording with it, and any
    /// corrupt history set aside earlier (it holds transcripts too). Then
    /// `PrivateDataEraser` deletes what was derived from it (suggestions,
    /// corrections, words, issues), after the history lock is released:
    /// store locks never nest. A pending marker, written before anything is
    /// deleted, makes the erase crash-safe: if the process dies before the
    /// eraser finishes, the next store write or recordings sweep finishes it.
    /// Throws `EraseIncompleteError` (history already cleared) when the erase
    /// couldn't finish; what's left is retried with backoff at recordings
    /// sweeps, then shown in Privacy & data. If clearing the history itself
    /// fails, the marker is discarded and nothing derived is erased.
    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        let eraser = PrivateDataEraser(paths: paths)
        var marker: PrivateDataEraser.Marker?
        // Through `StoreLock`, so the no-nesting assertion would catch the
        // eraser (or anything else taking a store lock) moving inside.
        try StoreLock.withLock(at: paths.sessionsLockFile) {
            do {
                marker = try eraser.markPending(.historyCleared)
            } catch {
                FileHandle.standardError.write(Data("vox: couldn't record the pending erase (\(error)); if Vox quits before it finishes, derived data may stay.\n".utf8))
            }
            do {
                try writeLocked([])
            } catch {
                // History is intact: its derived data must not be erased
                // later. Removed directly, without `erase.lock`: no lock
                // nests inside `sessions.lock` (markPending takes none either).
                if let marker { try? FileManager.default.removeItem(at: marker.url) }
                throw error
            }
            for backup in corruptBackups() { try? FileManager.default.removeItem(at: backup) }
            // `.historyCleared` below covers issue audio as well.
            recordings.deleteAllFiles()
            words.deleteAll()
        }
        try eraser.erase(.historyCleared, markers: marker.map { [$0] } ?? [])
    }

    /// Deletes every set-aside history file (Privacy & data's Delete, and
    /// "Delete all Insights data"). Returns how many went. Afterwards,
    /// recordings without an entry in the current history count as orphans
    /// again.
    @discardableResult
    public func deleteCorruptBackups() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let body = { () -> Int in
            self.corruptBackups().reduce(0) { count, url in
                count + ((try? FileManager.default.removeItem(at: url)) != nil ? 1 : 0)
            }
        }
        let removed = (try? FileLock.withLock(at: paths.sessionsLockFile, body)) ?? body()
        // Those entries' words sidecars are orphans now: sweep them at once
        // rather than at the next `vox record` or app sweep.
        if removed > 0 { sweepOrphanWordsLocked() }
        return removed
    }

    /// `sessions.json` files that couldn't be decoded and were set aside.
    public func corruptBackups() -> [URL] {
        let directory = paths.supportDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { $0.hasPrefix(VoxPaths.corruptSessionsPrefix) && $0.hasSuffix(".json") }
            .sorted()
            .map { directory.appendingPathComponent($0) }
    }

    /// Rewrites one entry in place (re-transcription the user chose to keep).
    /// Returns false when no entry has that id.
    ///
    /// When `rawTranscript` changes, the entry's words sidecar is replaced
    /// in the same critical section: by `words` if it describes the new
    /// text, otherwise deleted (a stale one would be ignored anyway).
    @discardableResult
    public func update(id: UUID, words sidecar: WordsSidecar? = nil, _ mutate: (inout SessionEntry) -> Void) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return try FileLock.withLock(at: paths.sessionsLockFile) {
            var entries = try loadLocked()
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
            let previousRaw = entries[index].rawTranscript
            mutate(&entries[index])
            entries[index].id = id
            try writeLocked(entries)
            let raw = entries[index].rawTranscript
            if raw != previousRaw {
                if let sidecar, let raw, sidecar.matches(raw: raw) {
                    try? words.write(sidecar, id: id)
                } else {
                    words.delete([id])
                }
            }
            return true
        }
    }

    /// Deletes words sidecars with no entry in history (left by an older
    /// binary that trimmed history), judged like the recordings sweep
    /// (`orphanReferenceIfSafe`) and under the history lock, so an entry
    /// being appended can't lose its sidecar. Returns how many went.
    @discardableResult
    public func sweepOrphanWords() -> Int {
        // Same order as append/clear/update (`lock`, then the file lock), so
        // a shared instance can't deadlock against them.
        lock.lock()
        defer { lock.unlock() }
        return sweepOrphanWordsLocked()
    }

    private func sweepOrphanWordsLocked() -> Int {
        let body = { () -> Int in
            let reference = self.corruptBackups().isEmpty ? self.startDatesLocked() : nil
            return self.words.sweepOrphans(sessions: reference.map { Set($0.keys) })
        }
        return (try? FileLock.withLock(at: paths.sessionsLockFile, body)) ?? 0
    }

    /// The ids in the current `sessions.json`, or `nil` when it exists but
    /// can't be decoded. A set-aside backup doesn't matter here: a new
    /// dictation's recording commits against the new history as usual.
    public func idsIfReadable() -> Set<UUID>? {
        startDatesIfReadable().map { Set($0.keys) }
    }

    /// Each entry's start date by id (when it was recorded), or `nil` when
    /// `sessions.json` exists but can't be decoded. Recordings expire by
    /// this. For the orphan decision use `orphanReferenceIfSafe()`.
    public func startDatesIfReadable() -> [UUID: Date]? {
        lock.lock()
        defer { lock.unlock() }
        return startDatesLocked()
    }

    /// `startDatesIfReadable` for a caller already holding `lock`.
    private func startDatesLocked() -> [UUID: Date]? {
        guard FileManager.default.fileExists(atPath: paths.sessionsFile.path) else { return [:] }
        guard let data = try? Data(contentsOf: paths.sessionsFile),
            let entries = try? VoxJSON.decoder().decode([SessionEntry].self, from: data)
        else { return nil }
        return Dictionary(entries.map { ($0.id, $0.startedAt ?? $0.createdAt) }, uniquingKeysWith: { first, _ in first })
    }

    /// What the recordings sweep may judge orphans against: the start dates
    /// in `sessions.json`, or `nil` when it can't be decoded or a corrupt
    /// history is set aside (its entries' recordings have no entry in the
    /// new history, but aren't orphans) — then nothing counts as an orphan
    /// until that backup is deleted.
    public func orphanReferenceIfSafe() -> [UUID: Date]? {
        guard corruptBackups().isEmpty else { return nil }
        return startDatesIfReadable()
    }

    private func loadLocked() throws -> [SessionEntry] {
        guard FileManager.default.fileExists(atPath: paths.sessionsFile.path) else { return [] }
        let data = try Data(contentsOf: paths.sessionsFile)
        // A corrupt history file must never break a transcription.
        return (try? VoxJSON.decoder().decode([SessionEntry].self, from: data)) ?? []
    }

    /// Like `loadLocked`, but a file that can't be decoded is moved aside
    /// (`sessions.corrupt-<time>.json`, owner-only) rather than overwritten
    /// by the next write: its transcripts can still be recovered, and kept
    /// recordings aren't mistaken for orphans of a history that only looks
    /// empty.
    private func loadForWritingLocked() throws -> [SessionEntry] {
        let file = paths.sessionsFile
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        if let entries = try? VoxJSON.decoder().decode([SessionEntry].self, from: data) { return entries }
        let backup = paths.corruptSessionsBackup(at: Date())
        try? FileManager.default.removeItem(at: backup)
        try FileManager.default.moveItem(at: file, to: backup)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        lastSetAside = backup
        return []
    }

    private func writeLocked(_ entries: [SessionEntry]) throws {
        try paths.createSupportDirectories()
        let data = try VoxJSON.encoder(pretty: true).encode(entries)
        try data.write(to: paths.sessionsFile, options: .atomic)
    }
}
