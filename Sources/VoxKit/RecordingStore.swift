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

    public static let off = RecordingRetention(rawValue: "off")
    public static let sevenDays = RecordingRetention(rawValue: "7d")
    public static let thirtyDays = RecordingRetention(rawValue: "30d")
    public static let forever = RecordingRetention(rawValue: "forever")
    public static let allCases: [RecordingRetention] = [.off, .sevenDays, .thirtyDays, .forever]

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
    /// Touched by `deleteAll()`; a save requested before it is dropped.
    static let clearedMarkerName = ".cleared"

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

    /// Creates `recordings/` owner-only (0700), tightening an existing one.
    public func createDirectory() throws {
        try paths.createSupportDirectories()
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: Self.directoryPermissions]
        )
        try fileManager.setAttributes([.posixPermissions: Self.directoryPermissions], ofItemAtPath: directory.path)
    }

    /// Owner read/write only (0600).
    public func restrict(_ url: URL) throws {
        try fileManager.setAttributes([.posixPermissions: Self.filePermissions], ofItemAtPath: url.path)
    }

    /// Brings an existing `recordings/` and its files to 0700/0600 (files
    /// written before permissions were enforced). Run by every sweep.
    public func restrictExisting() {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        try? fileManager.setAttributes([.posixPermissions: Self.directoryPermissions], ofItemAtPath: directory.path)
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] {
            try? restrict(directory.appendingPathComponent(name))
        }
    }

    /// Moves a finished partial file into place — but only if the session
    /// still wants it, decided under the history and recordings locks so a
    /// concurrent clear, delete-all or "off" can't be undone by a late save:
    ///
    /// - recordings are still on for `bundleID`, per `config.json` as it is
    ///   on disk now (a CLI change applies at once, whatever the app cached);
    /// - the session is still in history;
    /// - no delete-all ran after the save was requested.
    ///
    /// Otherwise the partial is deleted. Returns whether it was kept.
    @discardableResult
    public func commit(partialAt partial: URL, id: UUID, bundleID: String?, requestedAt: Date) throws -> Bool {
        try FileLock.withLock(at: paths.sessionsLockFile) {
            try FileLock.withLock(at: paths.recordingsLockFile) {
                let config = try? ConfigStore(paths: paths).load()
                let wanted = config?.keepsRecording(for: bundleID) == true
                    && SessionHistory(paths: paths, limit: nil).idsIfReadable()?.contains(id) == true
                    && (lastClearedAt().map { $0 < requestedAt } ?? true)
                guard wanted else {
                    try? fileManager.removeItem(at: partial)
                    return false
                }
                try restrict(partial)
                try place(partial, id: id)
                return true
            }
        }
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

    func lastClearedAt() -> Date? {
        let marker = directory.appendingPathComponent(Self.clearedMarkerName)
        return (try? fileManager.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date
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

    /// Deletes the recordings of these sessions, if any. Never throws: a
    /// recording that can't be removed now goes at the next sweep, as an
    /// orphan.
    @discardableResult
    public func delete<S: Sequence>(_ ids: S) -> Int where S.Element == UUID {
        var deleted = 0
        for id in ids {
            if (try? fileManager.removeItem(at: url(for: id))) != nil { deleted += 1 }
        }
        return deleted
    }

    /// Every recording and partial write. Returns how many recordings went.
    /// A save already in flight is dropped when it commits (see `commit`).
    @discardableResult
    public func deleteAll() -> Int {
        let body = { () -> Int in
            let count = self.recordings().count
            guard let names = try? self.fileManager.contentsOfDirectory(atPath: self.directory.path) else { return count }
            // Only when there is a directory: an encode in flight created it.
            let marker = self.directory.appendingPathComponent(Self.clearedMarkerName)
            if self.fileManager.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: Self.filePermissions]) {
                try? self.fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: marker.path)
            }
            for name in names where Self.id(fromFileName: name) != nil || Self.isPartial(name) {
                try? self.fileManager.removeItem(at: self.directory.appendingPathComponent(name))
            }
            return count
        }
        return (try? FileLock.withLock(at: paths.recordingsLockFile, body)) ?? body()
    }

    /// Enforces `retention` and tightens permissions:
    /// - off: deletes every recording;
    /// - 7 or 30 days: deletes recordings whose session started longer ago
    ///   (the file's date only when its session's date is unknown);
    /// - an unknown (newer) value: deletes nothing for age;
    /// - always: recordings whose session is no longer in history, and
    ///   abandoned partial writes.
    ///
    /// - Parameter sessions: each history entry's start date by id, or `nil`
    ///   when the history file could not be read (then no recording counts
    ///   as an orphan: a corrupt file must not wipe them).
    @discardableResult
    public func sweep(retention: RecordingRetention, sessions: [UUID: Date]?, now: Date = Date()) -> SweepResult {
        sweep(retention: retention, now: now, sessions: { sessions })
    }

    /// Sweeps against the current session history (`sessions.json`).
    @discardableResult
    public func sweep(retention: RecordingRetention, now: Date = Date()) -> SweepResult {
        let history = SessionHistory(paths: paths, limit: nil)
        return sweep(retention: retention, now: now, sessions: { history.startDatesIfReadable() })
    }

    private func sweep(retention: RecordingRetention, now: Date, sessions: () -> [UUID: Date]?) -> SweepResult {
        restrictExisting()
        // The files are listed before history is read: a recording is only
        // ever committed while its entry is in history, so every file listed
        // here already has its entry in what is read next.
        let listed = recordings()
        // Nothing kept: no need to read history.
        let known = listed.isEmpty ? nil : sessions()
        var result = SweepResult()
        let cutoff = retention.days.map { now.addingTimeInterval(-Double($0) * 86_400) }
        for recording in listed {
            let date = known?[recording.id] ?? recording.modified
            let expired = retention == .off || cutoff.map { date < $0 } ?? false
            let orphaned = known.map { $0[recording.id] == nil } ?? false
            guard expired || orphaned else { continue }
            guard (try? fileManager.removeItem(at: recording.url)) != nil else { continue }
            if expired { result.expired += 1 } else { result.orphaned += 1 }
        }
        result.partials = sweepPartials(now: now)
        return result
    }

    private func sweepPartials(now: Date) -> Int {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names where Self.isPartial(name) {
            let url = directory.appendingPathComponent(name)
            let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
            if now.timeIntervalSince(modified) > Self.partialMaxAge, (try? fileManager.removeItem(at: url)) != nil {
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
