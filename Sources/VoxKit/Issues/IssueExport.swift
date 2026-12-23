import Foundation

/// `vox issues export DIR` (TECH-DESIGN FR-6.7, review S18): `manifest.jsonl`
/// plus the flagged clips, as 0600 files in a new 0700 directory. The export
/// holds private audio and text, so it refuses a destination where it would
/// leave the Mac or land in a repository, unless told otherwise:
///
/// - inside a git work tree (`--allow-repo`);
/// - synced: an iCloud item (`isUbiquitousItem`), under
///   `~/Library/Mobile Documents` or `~/Library/CloudStorage` (Dropbox,
///   OneDrive, Google Drive…), or in Desktop or Documents while iCloud syncs
///   them (`--allow-synced`).
///
/// The checks look at the destination's nearest existing ancestor with
/// symbolic links resolved, so a link can't hide where it points.
public struct IssueExporter {
    public enum Refusal: Error, Equatable, CustomStringConvertible {
        case gitWorkTree(String)
        case synced(String)
        case notEmpty(String)
        case notADirectory(String)

        public var description: String {
            switch self {
            case .gitWorkTree(let root):
                "Not exporting into a git work tree (\(root)): the export holds your private audio and transcripts. Pass --allow-repo to do it anyway."
            case .synced(let why):
                "Not exporting to a synced folder (\(why)): the export holds your private audio and transcripts, and syncing would upload them. Pass --allow-synced to do it anyway."
            case .notEmpty(let path):
                "\(path) already exists and isn't empty. Export into a new folder."
            case .notADirectory(let path):
                "\(path) exists and isn't a folder."
            }
        }
    }

    /// One `manifest.jsonl` line: loads as an audio-and-text dataset.
    public struct ManifestLine: Codable, Equatable {
        public var id: UUID
        /// `audio/<id>.aac`, relative to the manifest, or nil (no clip).
        public var audio: String?
        /// G, if the owner gave it.
        public var said: String?
        /// R.
        public var heard: String?
        /// O.
        public var pasted: String
        public var mode: String
        public var model: String
        public var flaggedAt: Date
        public var smoothSuspect: Bool?
        public var note: String?
    }

    public struct Summary: Equatable {
        public var issues: Int
        public var clips: Int
    }

    public let paths: VoxPaths
    public let home: URL

    public init(paths: VoxPaths, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.paths = paths
        self.home = home
    }

    /// Throws a `Refusal` if `destination` isn't allowed.
    public func check(_ destination: URL, allowRepo: Bool = false, allowSynced: Bool = false) throws {
        let resolved = Self.resolvedExistingAncestor(of: destination)
        if !allowRepo, let root = Self.gitWorkTreeRoot(containing: resolved.existing) {
            throw Refusal.gitWorkTree(root.path)
        }
        if !allowSynced, let why = syncedReason(resolved) {
            throw Refusal.synced(why)
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw Refusal.notADirectory(destination.path) }
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []
            guard contents.isEmpty else { throw Refusal.notEmpty(destination.path) }
        }
    }

    @discardableResult
    public func export(to destination: URL, allowRepo: Bool = false, allowSynced: Bool = false) throws -> Summary {
        try check(destination, allowRepo: allowRepo, allowSynced: allowSynced)
        try SecureFile.createDirectory(at: destination)
        let store = IssueStore(paths: paths)
        let issues = store.issues()
        var manifest = Data()
        var clips = 0
        let encoder = VoxJSON.encoder()
        for issue in issues {
            var audio: String?
            let clip = store.audioURL(for: issue.session)
            if let data = try? Data(contentsOf: clip) {
                let name = "audio/\(issue.session.uuidString).\(IssueStore.fileExtension)"
                try SecureFile.writeAtomically(data, to: destination.appendingPathComponent(name))
                audio = name
                clips += 1
            }
            let line = ManifestLine(
                id: issue.session, audio: audio, said: store.truth(for: issue), heard: issue.snapshot.raw,
                pasted: issue.snapshot.output, mode: issue.snapshot.mode, model: issue.snapshot.model,
                flaggedAt: issue.flaggedAt, smoothSuspect: issue.instant?.smoothSuspect, note: issue.note
            )
            manifest.append(try encoder.encode(line))
            manifest.append(0x0A)
        }
        try SecureFile.writeAtomically(manifest, to: destination.appendingPathComponent("manifest.jsonl"))
        return Summary(issues: issues.count, clips: clips)
    }

    // MARK: Checks

    struct Resolved {
        /// The nearest existing ancestor, symbolic links resolved.
        var existing: URL
        /// The destination as it will be once created (resolved ancestor plus the rest).
        var full: URL
    }

    static func resolvedExistingAncestor(of url: URL) -> Resolved {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        let resolved = existing.resolvingSymlinksInPath()
        return Resolved(existing: resolved, full: rest.reduce(resolved) { $0.appendingPathComponent($1) })
    }

    static func gitWorkTreeRoot(containing url: URL) -> URL? {
        var current = url.standardizedFileURL
        while true {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) { return current }
            // "/" has no parent (deletingLastPathComponent would give "/..").
            guard current.pathComponents.count > 1 else { return nil }
            current = current.deletingLastPathComponent().standardizedFileURL
        }
    }

    func syncedReason(_ resolved: Resolved) -> String? {
        let path = resolved.full.path
        let home = home.resolvingSymlinksInPath().standardizedFileURL
        func under(_ relative: String) -> Bool {
            let base = home.appendingPathComponent(relative).path
            return path == base || path.hasPrefix(base + "/")
        }
        if under("Library/Mobile Documents") { return "iCloud Drive" }
        if under("Library/CloudStorage") { return "a cloud storage provider (Dropbox, OneDrive, Google Drive…)" }
        for folder in ["Desktop", "Documents"] where under(folder) {
            // iCloud's "Desktop & Documents Folders" keeps them in iCloud Drive.
            let synced = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/\(folder)").path
            if FileManager.default.fileExists(atPath: synced) { return "\(folder), synced by iCloud" }
        }
        #if os(macOS)
        if (try? resolved.existing.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true {
            return "an iCloud item"
        }
        #endif
        return nil
    }
}
