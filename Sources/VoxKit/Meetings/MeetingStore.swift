import Foundation

/// One meeting in the Meetings pane: its transcript and its own copy of the
/// recording (for click-to-seek), in `meetings/<id>/`.
public struct MeetingRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var createdAt: Date
    /// File name of the recording inside the meeting's folder.
    public var audioFile: String?
    /// A natively playable copy (`playback.m4a`), made only when the
    /// recording itself isn't (a container only ffmpeg reads). `nil`
    /// otherwise; Finder still shows `audioFile`.
    public var playbackFile: String?
    public var transcript: SpeakerTranscript

    public init(id: UUID = UUID(), createdAt: Date, audioFile: String?, transcript: SpeakerTranscript) {
        self.id = id
        self.createdAt = createdAt
        self.audioFile = audioFile
        self.transcript = transcript
    }

    /// The meeting's own date, else when it was imported.
    public var date: Date { transcript.startedAt ?? createdAt }
}

/// `VOX_HOME/meetings/<id>/meeting.json` plus the recording next to it.
/// Each meeting is its own folder, so deleting one removes everything it
/// kept, and one unreadable file hides only that meeting.
public struct MeetingStore: Sendable {
    public let directory: URL

    public init(paths: VoxPaths) {
        directory = paths.supportDirectory.appendingPathComponent("meetings", isDirectory: true)
    }

    public func folder(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func recordURL(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent("meeting.json")
    }

    public func audioURL(for record: MeetingRecord) -> URL? {
        file(record.audioFile, of: record.id)
    }

    /// What Play and click-to-seek open: the playable copy when there is
    /// one, else the recording.
    public func playbackURL(for record: MeetingRecord) -> URL? {
        file(record.playbackFile, of: record.id) ?? audioURL(for: record)
    }

    private func file(_ name: String?, of id: UUID) -> URL? {
        guard let name else { return nil }
        let url = folder(for: id).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Removes meeting folders that never got a `meeting.json`: an import
    /// interrupted by a quit or crash, whose copy of the recording would
    /// otherwise sit there unseen. A folder with a record, even an
    /// unreadable one, is the user's data and is kept, as is `keeping`
    /// (the import in progress). Returns what was removed.
    @discardableResult
    public func removeIncomplete(keeping: UUID? = nil) -> [UUID] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var removed: [UUID] = []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent), id != keeping,
                !FileManager.default.fileExists(atPath: recordURL(for: id).path)
            else { continue }
            if (try? FileManager.default.removeItem(at: folder)) != nil { removed.append(id) }
        }
        return removed
    }

    /// Newest first. Folders without a readable record are skipped.
    public func list() -> [MeetingRecord] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent),
                let data = try? Data(contentsOf: recordURL(for: id))
            else { return nil }
            return try? VoxJSON.decoder().decode(MeetingRecord.self, from: data)
        }
        .sorted { $0.date > $1.date }
    }

    /// Copies a recording in, as `audio.<ext>`, before transcription starts.
    /// A symlink is followed, so the copy is the audio, not a link that
    /// breaks when the original moves. Returns the copy's file name.
    public func importAudio(from source: URL, id: UUID) throws -> String {
        let source = source.resolvingSymlinksInPath()
        let type = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.type] as? FileAttributeType
        guard type == .typeRegular else {
            throw VoxError(code: .audio, message: "\(source.lastPathComponent) isn't a file Vox can import", detail: source.path)
        }
        let folder = folder(for: id)
        try SecureFile.createDirectory(at: directory)
        try SecureFile.createDirectory(at: folder)
        let ext = source.pathExtension.isEmpty ? "audio" : source.pathExtension.lowercased()
        let name = "audio.\(ext)"
        let destination = folder.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
        try? FileManager.default.setAttributes([.posixPermissions: SecureFile.filePermissions], ofItemAtPath: destination.path)
        return name
    }

    public func save(_ record: MeetingRecord) throws {
        try SecureFile.createDirectory(at: directory)
        try SecureFile.createDirectory(at: folder(for: record.id))
        let data = try VoxJSON.encoder(pretty: true).encode(record)
        try SecureFile.writeAtomically(data, to: recordURL(for: record.id))
    }

    /// Removes the meeting's folder: transcript, notes and recording.
    public func delete(_ id: UUID) throws {
        let folder = folder(for: id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.removeItem(at: folder)
    }

    public func deleteAll() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }
}

