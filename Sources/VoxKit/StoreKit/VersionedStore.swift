import Foundation

/// What a generation-checked store write did.
public enum StoreWriteOutcome<Value> {
    /// Written; `body`'s result.
    case written(Value)
    /// Not written: a `PrivateDataEraser` ran after the work began, so its
    /// data may come from something the owner has since deleted.
    case droppedAfterErase
    /// Not written: the file was written by a newer Vox (higher `version`).
    case readOnly

    public var didWrite: Bool {
        if case .written = self { return true }
        return false
    }

    public var value: Value? {
        if case .written(let value) = self { return value }
        return nil
    }
}

/// A store file this build can't parse at all (not JSON, not an object, or no
/// integer `version`). It is never written over: the owner can fix it, and a
/// typo must not cost them its contents.
public struct UnreadableStoreError: Error, CustomStringConvertible, Equatable {
    public let path: String
    public let reason: String

    public var description: String { "\(path) can't be read (\(reason)); it was left as it is" }
}

/// A `{"version": N, "entries": [...]}` JSON store (TECH-DESIGN §3.4):
/// `suggestions.json`, `rules.json`, `rule-stats.json`, `issues.json`.
///
/// - Entries decode leniently, one by one (snake_case, ISO-8601 dates via
///   `VoxJSON`). An entry that doesn't decode is skipped, kept as raw JSON,
///   and written back unchanged (after the known entries); so are top-level
///   keys this build doesn't know.
/// - **Unknown fields of a known entry** are kept too when `Entry` is
///   `Identifiable`: a key in the file that this build's `Entry` doesn't
///   decode is written back on the entry with the same `id`. (Top-level keys
///   of the entry only; nested unknown keys are not kept.) For an `Entry`
///   that isn't `Identifiable`, a new field needs a `version` bump, or an
///   older build rewriting the file drops it.
/// - A file whose `version` is higher than `version` is **read-only**: used if
///   its entries decode, never written.
/// - A file whose `version` is lower goes through `migrate` (if given) before
///   its entries decode, and is written back at `version`.
/// - Every write is a read-modify-write under the store's own lock
///   (`StoreLock`, so it never nests), generation-checked against
///   `EraseGeneration`, and written with `SecureFile.writeAtomically` (0600).
///   It first finishes any erase a crash interrupted (`PrivateDataEraser.resumePending()`).
/// - Reads take no lock: the file is only ever replaced by `rename`.
/// - The file's directory is the store's own (`vocab/`, `issues/`): a write
///   creates it, or tightens it, to 0700, and refuses to write through a
///   symbolic link anywhere below the support directory.
/// - Numbers in raw (kept) JSON are re-serialized, so `1.0` may come back as `1`.
public struct VersionedStore<Entry: Codable> {
    /// Converts entries written at `fromVersion` (raw JSON, one `Data` per
    /// entry) to this build's shape. Runs only when the file's version is
    /// lower than `version`. Throwing leaves the file unwritten.
    public typealias Migration = (_ fromVersion: Int, _ entries: [Data]) throws -> [Data]

    public let paths: VoxPaths
    public let file: URL
    public let lockFile: URL
    /// The schema version this build writes.
    public let version: Int
    public let generation: EraseGeneration
    /// The erase scopes this store's data derives from; a write is dropped
    /// if any of them was erased after it began.
    public let eraseScopes: Set<EraseScope>
    public let migrate: Migration?

    public init(
        file: URL, lockFile: URL, version: Int, paths: VoxPaths,
        eraseScopes: Set<EraseScope> = [.history], migrate: Migration? = nil
    ) {
        self.paths = paths
        self.file = file
        self.lockFile = lockFile
        self.version = version
        self.generation = EraseGeneration(paths: paths)
        self.eraseScopes = eraseScopes
        self.migrate = migrate
    }

    public struct Contents {
        /// The entries that decoded, in file order.
        public var entries: [Entry]
        /// Entries that didn't decode, as compact JSON, in file order. They
        /// are written back after `entries`.
        public let unknownEntries: [Data]
        /// The file's `version` (this build's for a missing file).
        public let fileVersion: Int
        /// Written by a newer Vox: never written by this one.
        public let isReadOnly: Bool
        /// Top-level keys other than `version` and `entries`, kept on write.
        let extraKeys: [String: Any]
        /// Per `Identifiable` entry id: the fields this build doesn't know.
        let unknownFields: [AnyHashable: [String: Any]]
    }

    /// The store's contents. A missing file is empty. Throws
    /// `UnreadableStoreError` for a file that can't be parsed at all.
    public func load() throws -> Contents {
        guard FileManager.default.fileExists(atPath: file.path) else {
            return Contents(entries: [], unknownEntries: [], fileVersion: version, isReadOnly: false, extraKeys: [:], unknownFields: [:])
        }
        return try parse(Data(contentsOf: file))
    }

    /// The entries that decode, or none for a missing or unreadable file.
    public func entries() -> [Entry] {
        (try? load().entries) ?? []
    }

    /// Reads, mutates and writes the store under its lock.
    ///
    /// - Parameter begunAt: `EraseGeneration.capture()` as captured when the
    ///   work that produced this write began, before reading what it derives
    ///   from. If an erase ran since, nothing is written.
    /// - Returns: what happened. `body` doesn't run for a dropped or read-only
    ///   write. Throws `UnreadableStoreError` (without writing) for a file
    ///   that can't be parsed, and anything `body` throws (without writing).
    @discardableResult
    public func update<Value>(begunAt: EraseStamp, _ body: (inout [Entry]) throws -> Value) throws -> StoreWriteOutcome<Value> {
        // Holding no lock yet: finish an erase a crash interrupted.
        _ = try? PrivateDataEraser(paths: paths).resumePending()
        let directory = file.deletingLastPathComponent()
        try SecureFile.requireNoSymlinks(below: paths.supportDirectory, to: directory)
        // Before the lock: `FileLock` would otherwise create the directory
        // with default permissions to hold the lock file.
        try SecureFile.createDirectory(at: directory)
        return try StoreLock.withLock(at: lockFile) {
            guard generation.permitsWrite(begunAt: begunAt, scopes: eraseScopes) else { return .droppedAfterErase }
            var contents = try load()
            guard !contents.isReadOnly else { return .readOnly }
            let value = try body(&contents.entries)
            try SecureFile.requireNoSymlinks(below: paths.supportDirectory, to: file)
            try SecureFile.writeAtomically(try serialize(contents), to: file)
            return .written(value)
        }
    }

    // MARK: - Encoding

    func parse(_ data: Data) throws -> Contents {
        guard let object = try? JSONSerialization.jsonObject(with: data),
            let top = object as? [String: Any]
        else { throw UnreadableStoreError(path: file.path, reason: "not a JSON object") }
        guard let fileVersion = Self.integer(top["version"]) else {
            throw UnreadableStoreError(path: file.path, reason: "no integer \"version\"")
        }
        var rawEntries: [Any]
        switch top["entries"] {
        case nil, is NSNull: rawEntries = []
        case let list as [Any]: rawEntries = list
        default: throw UnreadableStoreError(path: file.path, reason: "\"entries\" is not a list")
        }
        if fileVersion < version, let migrate {
            do {
                let encoded = try rawEntries.map { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
                rawEntries = try migrate(fileVersion, encoded).map { try JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
            } catch {
                throw UnreadableStoreError(path: file.path, reason: "migration from version \(fileVersion) failed: \(error)")
            }
        }
        let decoder = VoxJSON.decoder()
        let encoder = VoxJSON.encoder()
        var entries: [Entry] = []
        var unknown: [Data] = []
        var unknownFields: [AnyHashable: [String: Any]] = [:]
        for raw in rawEntries {
            guard let encoded = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed, .sortedKeys]) else {
                continue
            }
            guard let entry = try? decoder.decode(Entry.self, from: encoded) else {
                unknown.append(encoded)
                continue
            }
            entries.append(entry)
            // Keys in the file that don't survive decode → encode are fields
            // this build doesn't know; keep them for this entry's id.
            if let id = Self.identity(of: entry), let original = raw as? [String: Any],
                let projected = (try? encoder.encode(entry)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            {
                let extra = original.filter { projected[$0.key] == nil }
                if !extra.isEmpty { unknownFields[id] = extra }
            }
        }
        var extra = top
        extra.removeValue(forKey: "version")
        extra.removeValue(forKey: "entries")
        return Contents(
            entries: entries, unknownEntries: unknown, fileVersion: fileVersion,
            isReadOnly: fileVersion > version, extraKeys: extra, unknownFields: unknownFields
        )
    }

    func serialize(_ contents: Contents) throws -> Data {
        let encoder = VoxJSON.encoder()
        var list: [Any] = []
        for entry in contents.entries {
            var object = try JSONSerialization.jsonObject(with: encoder.encode(entry), options: [.fragmentsAllowed])
            if let id = Self.identity(of: entry), let kept = contents.unknownFields[id], var fields = object as? [String: Any] {
                for (key, value) in kept where fields[key] == nil { fields[key] = value }
                object = fields
            }
            list.append(object)
        }
        for raw in contents.unknownEntries {
            list.append(try JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed]))
        }
        var top = contents.extraKeys
        top["version"] = version
        top["entries"] = list
        var data = try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    static func identity(of entry: Entry) -> AnyHashable? {
        guard let identifiable = entry as? any Identifiable else { return nil }
        return hashableID(identifiable)
    }

    private static func hashableID<T: Identifiable>(_ value: T) -> AnyHashable { AnyHashable(value.id) }

    /// An integer JSON number; not a Bool (which `NSNumber` would also give
    /// as an `Int`) and not a fraction.
    static func integer(_ value: Any?) -> Int? {
        #if canImport(Darwin)
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        #else
        guard !(value is Bool) else { return nil }
        #endif
        return value as? Int
    }
}
