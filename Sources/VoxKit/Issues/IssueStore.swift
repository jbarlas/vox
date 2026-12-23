import Foundation

/// A dictation the owner flagged as wrong (TECH-DESIGN FR-6.1–6.4, §4.4):
/// one entry of `issues/issues.json`, keyed by its session id.
///
/// The snapshot is a copy, so the issue survives history trimming and
/// re-transcription. Fields added later (the diagnosis, lane 3c) must be
/// Optional; until then, this build keeps them on rewrite (`VersionedStore`
/// passes unknown fields of an `Identifiable` entry through).
public struct Issue: Codable, Sendable, Equatable, Identifiable {
    public var session: UUID
    public var flaggedAt: Date
    /// The `flag` correction event holding "What did you say?" (G), if given.
    public var correction: UUID?
    public var note: String?
    public var snapshot: Snapshot
    public var instant: Instant?

    public var id: UUID { session }

    public struct Snapshot: Codable, Sendable, Equatable {
        /// R: what Vox heard. `nil` when history kept only the output.
        public var raw: String?
        /// O: what was pasted or copied.
        public var output: String
        public var rHash: String?
        /// The exact `initial_prompt`, from the words sidecar (when it matches R).
        public var prompt: String?
        public var mode: String
        public var modeKind: ModeDefinition.Kind?
        public var model: String
        /// Bundle ID of the app the text went to, when Insights recorded it.
        public var app: String?
        public var startedAt: Date?
        /// `issues/audio/<id>.aac` when the clip was copied.
        public var audio: String?
    }

    /// The instant Smooth check (FR-6.4, §5.8): R against O, text only.
    public struct Instant: Codable, Sendable, Equatable {
        public var smoothSuspect: Bool
        /// Runs of 4+ dropped words with no self-correction cue.
        public var deleted: [String]
    }

    public init(session: UUID, flaggedAt: Date, correction: UUID? = nil, note: String? = nil, snapshot: Snapshot, instant: Instant? = nil) {
        self.session = session
        self.flaggedAt = flaggedAt
        self.correction = correction
        self.note = note
        self.snapshot = snapshot
        self.instant = instant
    }
}

public enum IssueError: Error, Equatable, CustomStringConvertible {
    /// Not in session history: it was trimmed, cleared, or its app is set to
    /// "Don't keep in session history" (FR-7.1), so there's nothing to flag.
    case notInHistory(UUID)
    case tooMany(Int)
    case notFlagged(UUID)
    /// `issues.json` was written by a newer Vox: this one doesn't change it.
    case readOnly

    public var description: String {
        switch self {
        case .notInHistory: "That dictation isn't in session history, so there's nothing to flag."
        case .tooMany(let limit): "Vox keeps at most \(limit) flagged dictations. Unflag some first."
        case .notFlagged: "That dictation isn't flagged."
        case .readOnly: "issues.json was written by a newer version of Vox; this one doesn't change it."
        }
    }
}

/// `issues/issues.json` and the flagged clips in `issues/audio/`.
///
/// - Every write is generation-checked (history scope) under `issues.lock`;
///   the flag's audio copy is placed inside the same lock scope only if
///   neither the history nor the audio generation moved since the flag
///   began (FR-6.2, FR-7.3), so a clear or delete-all racing a flag never
///   brings data back.
/// - A flagged clip is a copy, kept until the issue is unflagged, whatever
///   `output.keep_recordings` says. Delete flagged clips removes them all.
/// - `sweepOrphanAudio()` (run by every recordings sweep) deletes clips with
///   no issue and abandoned partial copies.
/// - Never touches `sessions.json`.
public final class IssueStore: @unchecked Sendable {
    public static let version = 1
    /// TECH-DESIGN §3.3.
    public static let maxIssues = 1_000
    public static let fileExtension = "aac"
    public static let partialMaxAge: TimeInterval = 3600

    public let paths: VoxPaths
    public var files: PrivateDataFiles { paths.privateData }
    let store: VersionedStore<Issue>
    /// Tests: runs after the clip is copied, before the issue is committed.
    var beforeCommit: (() -> Void)?

    public init(paths: VoxPaths) {
        self.paths = paths
        let files = paths.privateData
        self.store = VersionedStore(file: files.issuesFile, lockFile: files.issuesLockFile, version: Self.version, paths: paths)
    }

    public struct FlagResult: Sendable, Equatable {
        public var issue: Issue
        /// Flagged before: the answer and note were updated.
        public var updated: Bool
        public var keptClip: Bool
    }

    public struct Usage: Sendable, Equatable {
        public var count = 0
        public var bytes: Int64 = 0

        public init(count: Int = 0, bytes: Int64 = 0) {
            self.count = count
            self.bytes = bytes
        }
    }

    // MARK: Reading

    /// Newest flag first; none for a missing or unreadable file.
    public func issues() -> [Issue] {
        store.entries().sorted { $0.flaggedAt > $1.flaggedAt }
    }

    public func issue(_ id: UUID) -> Issue? {
        store.entries().first { $0.session == id }
    }

    public func flaggedIDs() -> Set<UUID> {
        Set(store.entries().map(\.session))
    }

    /// G: what the owner said they said, from the issue's correction event.
    public func truth(for issue: Issue) -> String? {
        guard let id = issue.correction else { return nil }
        return files.correctionLog.entries().last { $0.id == id }?.after
    }

    public func audioURL(for id: UUID) -> URL {
        files.issuesAudioDirectory.appendingPathComponent("\(id.uuidString).\(Self.fileExtension)")
    }

    func partialURL(for id: UUID) -> URL {
        files.issuesAudioDirectory.appendingPathComponent(".\(id.uuidString).partial.\(Self.fileExtension)")
    }

    /// The flagged clips on disk (Privacy & data).
    public func audioUsage() -> Usage {
        clipFiles().reduce(into: Usage()) { usage, url in
            usage.count += 1
            usage.bytes += ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
    }

    private func clipFiles() -> [URL] {
        let directory = files.issuesAudioDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { Self.id(fromFileName: $0) != nil }.map { directory.appendingPathComponent($0) }
    }

    // MARK: Flag and unflag

    /// Flags a session in history (FR-6.1–6.4): snapshots R, O, the mode,
    /// model, app, timestamps, the exact prompt and `r_hash`; runs the
    /// instant Smooth check; copies its kept recording, if any; and stores a
    /// non-empty `said` as a `flag` correction (ground truth, never a rule).
    /// Flagging again updates the answer and note.
    ///
    /// Returns `nil` when an erase ran while flagging (the flag is dropped,
    /// as the session it came from is gone).
    @discardableResult
    public func flag(
        _ id: UUID, said: String? = nil, note: String? = nil, app: String? = nil, now: Date = Date()
    ) throws -> FlagResult? {
        // Whole seconds: what issues.json keeps (ISO-8601).
        let now = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        // Captured before reading anything the flag derives from.
        let generation = EraseGeneration(paths: paths)
        let begunAt = generation.capture()
        guard let entry = (try? SessionHistory(paths: paths, limit: nil).entries())?.first(where: { $0.id == id }) else {
            throw IssueError.notInHistory(id)
        }
        let snapshot = makeSnapshot(entry, app: app ?? appBundleID(for: id))
        let instant = snapshot.raw.map { raw -> Issue.Instant in
            let check = SmoothCheck.check(raw: raw, output: snapshot.output)
            return Issue.Instant(smoothSuspect: check.smoothSuspect, deleted: check.deleted)
        }

        // Refused before anything is written (checked again under the lock),
        // so a refused flag leaves no ground truth behind.
        if (try store.load()).isReadOnly { throw IssueError.readOnly }
        let existing = store.entries()
        if !existing.contains(where: { $0.session == id }), existing.count >= Self.maxIssues {
            throw IssueError.tooMany(Self.maxIssues)
        }
        let answer = said?.trimmingCharacters(in: .whitespacesAndNewlines)
        var correctionID: UUID?
        if let answer, !answer.isEmpty {
            let event = CorrectionEvent(
                session: id, entry: .flag, at: now, before: snapshot.output, beforeIs: "output", after: answer,
                rHash: snapshot.rHash, mode: snapshot.mode, model: snapshot.model
            )
            guard try files.correctionLog.append(event, begunAt: begunAt).didWrite else { return nil }
            correctionID = event.id
        }

        // Copy the clip next to where it goes; it's placed under the lock.
        let partial = partialURL(for: id)
        defer { try? FileManager.default.removeItem(at: partial) }
        let recording = RecordingStore(paths: paths).url(for: id)
        var copied = false
        if FileManager.default.fileExists(atPath: recording.path), !FileManager.default.fileExists(atPath: audioURL(for: id).path) {
            try SecureFile.requireNoSymlinks(below: paths.supportDirectory, to: files.issuesAudioDirectory)
            try SecureFile.createDirectory(at: files.issuesDirectory)
            try SecureFile.createDirectory(at: files.issuesAudioDirectory)
            try? FileManager.default.removeItem(at: partial)
            if (try? FileManager.default.copyItem(at: recording, to: partial)) != nil {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
                copied = true
            }
        }

        beforeCommit?()
        var result: FlagResult?
        let outcome = try store.update(begunAt: begunAt) { entries -> Void in
            let index = entries.firstIndex { $0.session == id }
            if index == nil, entries.count >= Self.maxIssues { throw IssueError.tooMany(Self.maxIssues) }
            var issue = index.map { entries[$0] } ?? Issue(session: id, flaggedAt: now, snapshot: snapshot, instant: instant)
            if let correctionID { issue.correction = correctionID }
            if let note { issue.note = note.isEmpty ? nil : note }
            var kept = issue.snapshot.audio != nil && FileManager.default.fileExists(atPath: audioURL(for: id).path)
            // The audio scope too: a recordings delete-all since the flag began drops the copy.
            if copied, !kept, generation.permitsWrite(begunAt: begunAt, scopes: [.history, .audio]) {
                try FileManager.default.moveItem(at: partial, to: audioURL(for: id))
                SecureFile.syncDirectory(files.issuesAudioDirectory)
                issue.snapshot.audio = "issues/audio/\(id.uuidString).\(Self.fileExtension)"
                kept = true
            }
            if let index { entries[index] = issue } else { entries.insert(issue, at: 0) }
            result = FlagResult(issue: issue, updated: index != nil, keptClip: kept)
        }
        switch outcome {
        case .written: return result
        case .droppedAfterErase: return nil
        case .readOnly: throw IssueError.readOnly
        }
    }

    /// Removes the issue and its clip. Its "What did you say?" answer stays in
    /// the corrections log (ground truth; History clear erases it).
    public func unflag(_ id: UUID) throws {
        let outcome = try store.update(begunAt: EraseGeneration(paths: paths).capture()) { entries -> Bool in
            guard let index = entries.firstIndex(where: { $0.session == id }) else { return false }
            entries.remove(at: index)
            try? FileManager.default.removeItem(at: audioURL(for: id))
            return true
        }
        switch outcome {
        case .written(true), .droppedAfterErase: return
        case .written(false): throw IssueError.notFlagged(id)
        case .readOnly: throw IssueError.readOnly
        }
    }

    /// Privacy & data's Delete flagged clips: every clip goes (the issues
    /// stay, text only), through the eraser so a flag in flight drops its
    /// copy. Returns how many clips went.
    @discardableResult
    public func deleteFlaggedClips() throws -> Int {
        let count = audioUsage().count
        let eraser = PrivateDataEraser(paths: paths)
        try eraser.erase(.flaggedClipsDeleted)
        guard FileManager.default.fileExists(atPath: files.issuesFile.path) else { return count }
        try store.update(begunAt: EraseGeneration(paths: paths).capture()) { entries in
            for index in entries.indices { entries[index].snapshot.audio = nil }
        }
        return count
    }

    /// Deletes clips with no issue (an unflag that died part-way, an older
    /// Vox editing issues.json) and partial copies older than an hour. An
    /// unreadable `issues.json` deletes nothing. Returns how many went.
    @discardableResult
    public func sweepOrphanAudio(now: Date = Date()) -> Int {
        let directory = files.issuesAudioDirectory
        guard FileManager.default.fileExists(atPath: directory.path),
            SecureFile.firstSymlink(below: paths.supportDirectory, to: directory) == nil
        else { return 0 }
        let body = { () -> Int in
            guard let known = (try? self.store.load()).map({ Set($0.entries.map(\.session)) }) else { return 0 }
            var removed = 0
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
                let url = directory.appendingPathComponent(name)
                let orphan: Bool
                if let id = Self.id(fromFileName: name) {
                    orphan = !known.contains(id)
                } else if Self.isPartial(name) {
                    let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
                    orphan = now.timeIntervalSince(modified) > Self.partialMaxAge
                } else {
                    orphan = false
                }
                if orphan, (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
            }
            return removed
        }
        return (try? StoreLock.withLock(at: files.issuesLockFile, body)) ?? 0
    }

    // MARK: Helpers

    func makeSnapshot(_ entry: SessionEntry, app: String?) -> Issue.Snapshot {
        let raw = entry.rawTranscript
        let sidecar = raw.flatMap { raw in WordsStore(paths: paths).read(id: entry.id).flatMap { $0.matches(raw: raw) ? $0 : nil } }
        return Issue.Snapshot(
            raw: raw, output: entry.transcript, rHash: raw.map(TranscriptHash.rHash),
            prompt: sidecar?.prompt, mode: entry.mode, modeKind: entry.modeKind, model: entry.model,
            app: app, startedAt: entry.startedAt ?? entry.createdAt, audio: nil
        )
    }

    private func appBundleID(for id: UUID) -> String? {
        InsightsStore(paths: paths).rows().last { $0.id == id }?.app?.bundleID
    }

    static func id(fromFileName name: String) -> UUID? {
        guard !name.hasPrefix("."), name.hasSuffix("." + fileExtension) else { return nil }
        return UUID(uuidString: String(name.dropLast(fileExtension.count + 1)))
    }

    static func isPartial(_ name: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix(".partial." + fileExtension)
    }
}
