import Foundation

/// How long kept dictation audio stays (`output.keep_recordings`).
public enum RecordingRetention: String, Codable, Sendable, CaseIterable {
    case off
    case sevenDays = "7d"
    case thirtyDays = "30d"
    case forever

    /// `nil` for `.off` and `.forever`.
    public var days: Int? {
        switch self {
        case .sevenDays: 7
        case .thirtyDays: 30
        case .off, .forever: nil
        }
    }

    public var isOn: Bool { self != .off }

    public var label: String {
        switch self {
        case .off: "Off"
        case .sevenDays: "7 days"
        case .thirtyDays: "30 days"
        case .forever: "Forever"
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

    /// A value this build doesn't know (written by a newer one) reads as
    /// off rather than making all of `config.json` fail to decode.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RecordingRetention(rawValue: raw) ?? .off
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

    public func createDirectory() throws {
        try paths.createSupportDirectories()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Moves a finished partial file into place, replacing any older
    /// recording for the same session.
    public func commit(partialAt partial: URL, id: UUID) throws {
        let destination = url(for: id)
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: partial)
        } else {
            try fileManager.moveItem(at: partial, to: destination)
        }
    }

    /// Copies an already-encoded file in (tests and tooling).
    public func importFile(at source: URL, id: UUID) throws {
        try createDirectory()
        let partial = partialURL(for: id)
        try? fileManager.removeItem(at: partial)
        try fileManager.copyItem(at: source, to: partial)
        try commit(partialAt: partial, id: id)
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
    @discardableResult
    public func deleteAll() -> Int {
        let count = recordings().count
        if let names = try? fileManager.contentsOfDirectory(atPath: directory.path) {
            for name in names where Self.id(fromFileName: name) != nil || Self.isPartial(name) {
                try? fileManager.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        return count
    }

    /// Enforces `retention`: removes recordings older than its period (all
    /// of them when it is off), recordings whose session is no longer in
    /// history, and abandoned partial writes.
    ///
    /// - Parameter keptIDs: the ids in session history, or `nil` when the
    ///   history file could not be read (then no recording counts as an
    ///   orphan: a corrupt file must not wipe them).
    @discardableResult
    public func sweep(retention: RecordingRetention, keptIDs: Set<UUID>?, now: Date = Date()) -> SweepResult {
        sweep(retention: retention, now: now, keptIDs: { keptIDs })
    }

    /// Sweeps against the current session history (`sessions.json`).
    @discardableResult
    public func sweep(retention: RecordingRetention, now: Date = Date()) -> SweepResult {
        let history = SessionHistory(paths: paths, limit: nil)
        return sweep(retention: retention, now: now, keptIDs: { history.idsIfReadable() })
    }

    private func sweep(retention: RecordingRetention, now: Date, keptIDs: () -> Set<UUID>?) -> SweepResult {
        // The files are listed before history is read: a recording is only
        // ever written after its entry is appended, so every file listed
        // here already has its entry in what is read next.
        let listed = recordings()
        // Nothing kept: no need to read history.
        let kept = listed.isEmpty ? nil : keptIDs()
        var result = SweepResult()
        let cutoff = retention.days.map { now.addingTimeInterval(-Double($0) * 86_400) }
        for recording in listed {
            let expired = !retention.isOn || cutoff.map { recording.modified < $0 } ?? false
            let orphaned = kept.map { !$0.contains(recording.id) } ?? false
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
