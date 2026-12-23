import Foundation

/// How long kept dictation audio stays (`output.keep_recordings`).
///
/// A string-backed struct rather than an enum so a value written by a newer
/// Vox survives a round trip through this one: it is kept as written, stops
/// new recordings, and deletes nothing (see `isKnown`).
public struct RecordingRetention: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// A string as written. A hand-edited `true`/`false` or `7`/`30` reads
    /// the way `vox config set` takes it, so it can't make the whole
    /// config.json unreadable. Any other number becomes an unknown value,
    /// which records nothing and deletes nothing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            self.init(rawValue: string)
        } else if let bool = try? container.decode(Bool.self) {
            self = bool ? .forever : .off
        } else if let number = try? container.decode(Int.self) {
            self = RecordingRetention(argument: String(number)) ?? RecordingRetention(rawValue: String(number))
        } else {
            self = try RecordingRetention(rawValue: container.decode(String.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let off = RecordingRetention(rawValue: "off")
    public static let sevenDays = RecordingRetention(rawValue: "7d")
    public static let thirtyDays = RecordingRetention(rawValue: "30d")
    public static let forever = RecordingRetention(rawValue: "forever")
    public static let allCases: [RecordingRetention] = [.off, .sevenDays, .thirtyDays, .forever]
    /// Display only, never written: the key is missing from config.json
    /// (an older Vox rewriting the file drops it) while recordings are kept.
    /// Nothing new is recorded and nothing is deleted until a period, or
    /// Off, is picked. See `display(setting:hasRecordings:)`.
    public static let notSet = RecordingRetention(rawValue: "not set")
    /// What `vox config get output.keep_recordings` prints for a missing
    /// key, and what `config set` takes to remove it.
    public static let unsetArgument = "unset"

    /// What to show for `output.keep_recordings`: the setting, or for a
    /// missing key `.notSet` while recordings exist (they are kept, not
    /// expiring) and Off when there are none (a fresh install).
    public static func display(setting: RecordingRetention?, hasRecordings: Bool) -> RecordingRetention {
        setting ?? (hasRecordings ? .notSet : .off)
    }

    /// False for a value this build doesn't know (a newer Vox wrote it).
    public var isKnown: Bool { Self.allCases.contains(self) }

    /// `nil` for off, forever and unknown values.
    public var days: Int? {
        switch self {
        case .sevenDays: 7
        case .thirtyDays: 30
        default: nil
        }
    }

    /// Whether new dictations keep audio. An unknown value doesn't record:
    /// this build can't honour a period it doesn't understand.
    public var isOn: Bool { isKnown && self != .off }

    public var label: String {
        switch self {
        case .off: "Off"
        case .sevenDays: "7 days"
        case .thirtyDays: "30 days"
        case .forever: "Forever"
        case .notSet: "Not set"
        default: "\(rawValue) (newer Vox)"
        }
    }

    /// `vox config set output.keep_recordings …`: also `7`, `30`, `7days`,
    /// `false`/`none` for off.
    public init?(argument: String) {
        let value = argument.lowercased().replacingOccurrences(of: " ", with: "")
        switch value {
        case "off", "false", "no", "none", "0": self = .off
        case "7d", "7", "7days": self = .sevenDays
        case "30d", "30", "30days": self = .thirtyDays
        case "forever", "always", "on", "true": self = .forever
        default: return nil
        }
    }
}

extension VoxConfig {
    /// Whether a dictation started in `bundleID` keeps its audio: only when
    /// recordings are on and its transcript goes into session history (the
    /// audio is filed under that entry's id). An app set to "Don't keep in
    /// session history" never keeps audio.
    public func keepsRecording(for bundleID: String?) -> Bool {
        output.recordingRetention.isOn
            && output.keepSessionHistory
            && insightsSettings.keepsSessionHistory(for: bundleID)
    }
}

/// Kept dictation audio: `recordings/<session id>.aac` in the Vox support
/// directory, one file per session history entry. File operations only;
/// encoding lives in VoxCore (`RecordingEncoder`), so this half is testable
/// anywhere.
///
/// A file is written as `.<id>.partial.aac` and renamed into place, so a
/// sweep never sees, or deletes, a half-written recording.
public final class RecordingStore: @unchecked Sendable {
    public static let fileExtension = "aac"
    /// A partial file this old was abandoned by a crashed write.
    public static let partialMaxAge: TimeInterval = 3600
    /// Owner-only: this is someone's voice, whatever `VOX_HOME` points at.
    public static let directoryPermissions = 0o700
    public static let filePermissions = 0o600

    public struct Recording: Sendable, Equatable {
        public var id: UUID
        public var url: URL
        public var bytes: Int64
        public var modified: Date
    }

    public struct Usage: Sendable, Equatable {
        public var count: Int
        public var bytes: Int64

        public init(count: Int = 0, bytes: Int64 = 0) {
            self.count = count
            self.bytes = bytes
        }
    }

    public struct SweepResult: Sendable, Equatable {
        /// Older than the retention period (or every file, with recordings off).
        public var expired = 0
        /// No session history entry any more.
        public var orphaned = 0
        /// Abandoned partial writes.
        public var partials = 0

        public var total: Int { expired + orphaned + partials }
    }

    public let paths: VoxPaths
    private let fileManager: FileManager

    public init(paths: VoxPaths = VoxPaths(), fileManager: FileManager = .default) {
        self.paths = paths
        self.fileManager = fileManager
    }

    public var directory: URL { paths.recordingsDirectory }

    public func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).\(Self.fileExtension)")
    }

    /// Where an encoder writes before `commit(partialAt:id:)`.
    public func partialURL(for id: UUID) -> URL {
        directory.appendingPathComponent(".\(id.uuidString).partial.\(Self.fileExtension)")
    }

    public func hasRecording(_ id: UUID) -> Bool {
        fileManager.fileExists(atPath: url(for: id).path)
    }

    /// Creates `recordings/` owner-only (0700), tightening an existing one,
    /// and excluded from Time Machine. Refuses a symlink in its place: audio
    /// stays inside the support directory.
    public func createDirectory() throws {
        try paths.createSupportDirectories()
        if isSymlink(directory) {
            throw VoxError.config(
                "Not keeping recordings: \(directory.path) is a symbolic link",
                detail: "Kept audio is only written inside the Vox support directory."
            )
        }
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: Self.directoryPermissions]
        )
        try fileManager.setAttributes([.posixPermissions: Self.directoryPermissions], ofItemAtPath: directory.path)
        excludeFromBackup()
    }

    /// Kept audio doesn't go into Time Machine backups. (Snapshots taken
    /// before this ran can still hold earlier copies until they expire.)
    private func excludeFromBackup() {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }

    func isExcludedFromBackup() -> Bool {
        (try? directory.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true
    }

    private func isSymlink(_ url: URL) -> Bool {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeSymbolicLink
    }

    /// Owner read/write only (0600).
    public func restrict(_ url: URL) throws {
        try fileManager.setAttributes([.posixPermissions: Self.filePermissions], ofItemAtPath: url.path)
    }

    /// Brings an existing `recordings/` and its files to 0700/0600 (files
    /// written before permissions were enforced). Run by every sweep.
    public func restrictExisting() {
        var isDirectory: ObjCBool = false
        guard !isSymlink(directory),
            fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return }
        try? fileManager.setAttributes([.posixPermissions: Self.directoryPermissions], ofItemAtPath: directory.path)
        excludeFromBackup()
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let url = directory.appendingPathComponent(name)
            if !isSymlink(url) { try? restrict(url) }
        }
    }

    /// Moves a finished partial file into place — but only if the session
    /// still wants it, decided under the recordings lock so a concurrent
    /// clear, delete-all or "off" can't be undone by a late save:
    ///
    /// - recordings are still on for `bundleID`, per `config.json` as it is
    ///   on disk now (a CLI change applies at once, whatever the app cached;
    ///   an unreadable config keeps nothing);
    /// - the session is still in history;
    /// - no delete-all ran since `generation` was read (`deleteAll()` bumps
    ///   a counter, not a timestamp, so a clock change can't block saves).
    ///
    /// Otherwise the partial is deleted. Returns whether it was kept.
    ///
    /// History is read without its lock: it is replaced atomically, and
    /// every removal from it deletes the entry's audio afterwards under the
    /// recordings lock, so whichever side runs second cleans up. A dictation
    /// appending to history never waits for this.
    @discardableResult
    public func commit(partialAt partial: URL, id: UUID, bundleID: String?, generation: Int) throws -> Bool {
        try FileLock.withLock(at: paths.recordingsLockFile) {
            let config = try? ConfigStore(paths: paths).load()
            let wanted = config?.keepsRecording(for: bundleID) == true
                && self.generation() == generation
                && SessionHistory(paths: paths, limit: nil).idsIfReadable()?.contains(id) == true
            guard wanted else {
                try? fileManager.removeItem(at: partial)
                return false
            }
            try restrict(partial)
            try place(partial, id: id)
            return true
        }
    }

    /// Bumped by every `deleteAll()`. A save reads it when requested and is
    /// dropped at commit if it changed.
    public func generation() -> Int {
        guard let data = try? Data(contentsOf: paths.recordingsGenerationFile),
            let text = String(data: data, encoding: .utf8)
        else { return 0 }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private func bumpGeneration() {
        try? paths.createSupportDirectories()
        let next = String(generation() &+ 1)
        try? Data(next.utf8).write(to: paths.recordingsGenerationFile, options: .atomic)
    }

    private func place(_ partial: URL, id: UUID) throws {
        let destination = url(for: id)
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: partial)
        } else {
            try fileManager.moveItem(at: partial, to: destination)
        }
    }

    /// Copies an already-encoded file in, unconditionally (tests and
    /// tooling). Dated now, not with the source's modification date.
    public func importFile(at source: URL, id: UUID) throws {
        try createDirectory()
        let partial = partialURL(for: id)
        try? fileManager.removeItem(at: partial)
        try fileManager.copyItem(at: source, to: partial)
        try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: partial.path)
        try restrict(partial)
        try place(partial, id: id)
    }

    /// Every finished recording, newest first.
    public func recordings() -> [Recording] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.compactMap { name -> Recording? in
            guard let id = Self.id(fromFileName: name) else { return nil }
            let url = directory.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return nil }
            return Recording(
                id: id,
                url: url,
                bytes: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                modified: attributes[.modificationDate] as? Date ?? .distantPast
            )
        }
        .sorted { $0.modified > $1.modified }
    }

    public func ids() -> Set<UUID> {
        Set(recordings().map(\.id))
    }

    public func usage() -> Usage {
        recordings().reduce(into: Usage()) { usage, recording in
            usage.count += 1
            usage.bytes += recording.bytes
        }
    }

    /// Deletes the recordings of these sessions, if any, under the
    /// recordings lock (see `commit`). Never throws: a recording that can't
    /// be removed now goes at the next sweep, as an orphan.
    @discardableResult
    public func delete<S: Sequence>(_ ids: S) -> Int where S.Element == UUID {
        let ids = Array(ids)
        guard !ids.isEmpty else { return 0 }
        let body = { () -> Int in
            var deleted = 0
            for id in ids {
                if (try? self.fileManager.removeItem(at: self.url(for: id))) != nil { deleted += 1 }
            }
            return deleted
        }
        return (try? FileLock.withLock(at: paths.recordingsLockFile, body)) ?? body()
    }

    /// Every recording and partial write, and flagged issue audio
    /// (`PrivateDataEraser`, after the recordings lock is released). Returns
    /// how many recordings went. A save already in flight is dropped when it
    /// commits (see `commit`).
    @discardableResult
    public func deleteAll() -> Int {
        // Marked before anything is deleted: a crash before the eraser
        // finishes leaves the marker, and the next sweep finishes the erase.
        let eraser = PrivateDataEraser(paths: paths)
        var marker: PrivateDataEraser.Marker?
        do {
            marker = try eraser.markPending(.recordingsDeleted)
        } catch {
            FileHandle.standardError.write(Data("vox: couldn't record the pending erase (\(error)); if Vox quits before it finishes, issue audio may stay.\n".utf8))
        }
        let count = deleteAllFiles()
        lastEraseError = PrivateDataEraser.reporting {
            try eraser.erase(.recordingsDeleted, markers: marker.map { [$0] } ?? [])
        }
        return count
    }

    /// Set when this instance's last erase of issue audio (`deleteAll()`, or
    /// a recordings-off sweep) couldn't finish. It is retried at the next
    /// sweep; the CLI and the app can say so.
    public private(set) var lastEraseError: Error?

    /// `deleteAll()` without the eraser: `SessionHistory.clear()` runs the
    /// wider `.historyCleared` erase itself once its own lock is released.
    @discardableResult
    func deleteAllFiles() -> Int {
        let body = { () -> Int in
            self.bumpGeneration()
            let count = self.recordings().count
            self.removeFiles(partials: true)
            return count
        }
        return (try? FileLock.withLock(at: paths.recordingsLockFile, body)) ?? body()
    }

    private func removeFiles(partials: Bool) {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where Self.id(fromFileName: name) != nil || (partials && Self.isPartial(name)) {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Enforces `retention` and tightens permissions. Fails safe: only a
    /// setting this build understands deletes anything.
    /// - `nil` (the key is missing: never set, or dropped by an older Vox
    ///   rewriting `config.json`) or an unknown (newer) value: deletes
    ///   nothing but abandoned partial writes. Pass `nil` too when
    ///   `config.json` can't be read.
    /// - off (written explicitly): deletes every recording and partial.
    /// - 7 or 30 days: deletes recordings whose session started longer ago
    ///   (the file's date only when its session's date is unknown);
    /// - a known setting also deletes recordings whose session is no longer
    ///   in history, and abandoned partial writes.
    ///
    /// - Parameter sessions: each history entry's start date by id, or `nil`
    ///   when the history file could not be read, or was once found corrupt
    ///   (then no recording counts as an orphan: a corrupt file must not
    ///   wipe them).
    @discardableResult
    public func sweep(retention: RecordingRetention?, sessions: [UUID: Date]?, now: Date = Date()) -> SweepResult {
        sweep(retention: retention, now: now, sessions: { sessions })
    }

    /// Sweeps per `config.json` as it is on disk now, against the current
    /// session history. Returns `nil`, having deleted nothing, when the
    /// config can't be read (missing, or a value this build can't decode):
    /// never sweep by a fallback or default config.
    @discardableResult
    public func sweepPerConfig(now: Date = Date()) -> (config: VoxConfig, result: SweepResult)? {
        guard let config = try? ConfigStore(paths: paths).load() else { return nil }
        return (config, sweep(retention: config.output.keepRecordings, now: now))
    }

    /// Sweeps against the current session history (`sessions.json`).
    @discardableResult
    public func sweep(retention: RecordingRetention?, now: Date = Date()) -> SweepResult {
        let history = SessionHistory(paths: paths, limit: nil)
        return sweep(retention: retention, now: now, sessions: { history.orphanReferenceIfSafe() })
    }

    private func sweep(retention: RecordingRetention?, now: Date, sessions: () -> [UUID: Date]?) -> SweepResult {
        // Every launch, every `vox record` and the app's daily timer sweep:
        // retry any erase a crash interrupted or that failed, once its
        // backoff has passed (holding no lock yet).
        if !PrivateDataEraser(paths: paths).pendingMarkers().isEmpty {
            lastEraseError = PrivateDataEraser.reporting { try PrivateDataEraser(paths: paths).resumePending(now: now) }
        }
        // Flagged clips with no issue any more (FR-6.2).
        IssueStore(paths: paths).sweepOrphanAudio(now: now)
        restrictExisting()
        var result = SweepResult()
        guard let retention, retention.isKnown else {
            result.partials = sweepPartials(now: now, all: false)
            return result
        }
        if retention == .off {
            // Off means off now, partial writes included: a save in flight
            // is dropped at commit anyway.
            let body = { () -> Void in
                result.expired = self.recordings().count
                self.removeFiles(partials: false)
                result.partials = self.sweepPartials(now: now, all: true)
            }
            if (try? FileLock.withLock(at: paths.recordingsLockFile, body)) == nil { body() }
            // Flagged issue audio goes too, but only when this sweep found
            // something to delete (recordings, partials or issue audio): with
            // recordings already off, every `vox record` sweeps, and bumping
            // on a no-op would drop in-flight audio copies (review R2-B1).
            // `.recordingsDeleted` bumps only the audio generation, so it
            // never drops a history-derived write.
            let eraser = PrivateDataEraser(paths: paths)
            if result.total > 0 || eraser.hasData(for: .recordingsDeleted) {
                lastEraseError = PrivateDataEraser.reporting { try eraser.erase(.recordingsDeleted) }
            }
            return result
        }
        // The files are listed before history is read: a recording is only
        // ever committed while its entry is in history, so every file listed
        // here already has its entry in what is read next.
        let listed = recordings()
        // Nothing kept: no need to read history.
        let known = listed.isEmpty ? nil : sessions()
        let cutoff = retention.days.map { now.addingTimeInterval(-Double($0) * 86_400) }
        for recording in listed {
            let date = known?[recording.id] ?? recording.modified
            let expired = cutoff.map { date < $0 } ?? false
            let orphaned = known.map { $0[recording.id] == nil } ?? false
            guard expired || orphaned else { continue }
            guard (try? fileManager.removeItem(at: recording.url)) != nil else { continue }
            if expired { result.expired += 1 } else { result.orphaned += 1 }
        }
        result.partials = sweepPartials(now: now, all: false)
        return result
    }

    private func sweepPartials(now: Date, all: Bool) -> Int {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names where Self.isPartial(name) {
            let url = directory.appendingPathComponent(name)
            let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
            if all || now.timeIntervalSince(modified) > Self.partialMaxAge, (try? fileManager.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }

    static func id(fromFileName name: String) -> UUID? {
        guard !name.hasPrefix("."), name.hasSuffix("." + fileExtension) else { return nil }
        return UUID(uuidString: String(name.dropLast(fileExtension.count + 1)))
    }

    static func isPartial(_ name: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix(".partial." + fileExtension)
    }
}

/// Finds the session a user means by an id or a unique prefix of one
/// (`vox transcribe --session 3F2A`), among those with a kept recording.
public enum RecordingSessions {
    public static func resolve(_ query: String, entries: [SessionEntry], store: RecordingStore) throws -> UUID {
        let needle = query.trimmingCharacters(in: .whitespaces).uppercased()
        guard !needle.isEmpty else { throw VoxError.config("Give a session id") }
        let kept = store.ids()
        if let exact = UUID(uuidString: needle) {
            guard kept.contains(exact) else { throw missing(query, entries: entries, id: exact) }
            return exact
        }
        let matches = kept.filter { $0.uuidString.hasPrefix(needle) }
        switch matches.count {
        case 1: return matches.first!
        case 0:
            throw VoxError.config(
                "No kept recording for session '\(query)'",
                detail: "`vox recordings list` shows the sessions that have one."
            )
        default:
            throw VoxError.config("Session prefix '\(query)' matches \(matches.count) recordings; give more of the id")
        }
    }

    /// Reads session history from `paths`.
    public static func resolve(_ query: String, paths: VoxPaths) throws -> UUID {
        let entries = (try? SessionHistory(paths: paths, limit: nil).entries()) ?? []
        return try resolve(query, entries: entries, store: RecordingStore(paths: paths))
    }

    private static func missing(_ query: String, entries: [SessionEntry], id: UUID) -> VoxError {
        entries.contains { $0.id == id }
            ? VoxError.config("Session '\(query)' has no kept recording", detail: "Recordings are kept only while output.keep_recordings is on.")
            : VoxError.config("No kept recording for session '\(query)'", detail: "`vox recordings list` shows the sessions that have one.")
    }
}
