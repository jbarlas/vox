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
///   and written back unchanged; so are top-level keys this build doesn't know.
/// - A file whose `version` is higher than `version` is **read-only**: used if
///   its entries decode, never written.
/// - Every write is a read-modify-write under the store's own lock
///   (`StoreLock`, so it never nests), generation-checked against
///   `EraseGeneration`, and written with `SecureFile.writeAtomically` (0600).
/// - Reads take no lock: the file is only ever replaced by `rename`.
/// - The file's directory is the store's own (`vocab/`, `issues/`): a write
///   creates it, or tightens it, to 0700.
public struct VersionedStore<Entry: Codable> {
    public let file: URL
    public let lockFile: URL
    /// The schema version this build writes.
    public let version: Int
    public let generation: EraseGeneration
    /// The erase scopes this store's data derives from; a write is dropped
    /// if any of them was erased after it began.
    public let eraseScopes: Set<EraseScope>

    public init(file: URL, lockFile: URL, version: Int, paths: VoxPaths, eraseScopes: Set<EraseScope> = [.history]) {
        self.file = file
        self.lockFile = lockFile
        self.version = version
        self.generation = EraseGeneration(paths: paths)
        self.eraseScopes = eraseScopes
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
    }

    /// The store's contents. A missing file is empty. Throws
    /// `UnreadableStoreError` for a file that can't be parsed at all.
    public func load() throws -> Contents {
        guard FileManager.default.fileExists(atPath: file.path) else {
            return Contents(entries: [], unknownEntries: [], fileVersion: version, isReadOnly: false, extraKeys: [:])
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
        // Before the lock: `FileLock` would otherwise create the directory
        // with default permissions to hold the lock file.
        try SecureFile.createDirectory(at: file.deletingLastPathComponent())
        return try StoreLock.withLock(at: lockFile) {
            guard generation.permitsWrite(begunAt: begunAt, scopes: eraseScopes) else { return .droppedAfterErase }
            var contents = try load()
            guard !contents.isReadOnly else { return .readOnly }
            let value = try body(&contents.entries)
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
        let rawEntries: [Any]
        switch top["entries"] {
        case nil, is NSNull: rawEntries = []
        case let list as [Any]: rawEntries = list
        default: throw UnreadableStoreError(path: file.path, reason: "\"entries\" is not a list")
        }
        let decoder = VoxJSON.decoder()
        var entries: [Entry] = []
        var unknown: [Data] = []
        for raw in rawEntries {
            guard let encoded = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed, .sortedKeys]) else {
                continue
            }
            if let entry = try? decoder.decode(Entry.self, from: encoded) {
                entries.append(entry)
            } else {
                unknown.append(encoded)
            }
        }
        var extra = top
        extra.removeValue(forKey: "version")
        extra.removeValue(forKey: "entries")
        return Contents(
            entries: entries, unknownEntries: unknown, fileVersion: fileVersion,
            isReadOnly: fileVersion > version, extraKeys: extra
        )
    }

    func serialize(_ contents: Contents) throws -> Data {
        let encoder = VoxJSON.encoder()
        var list: [Any] = []
        for entry in contents.entries {
            list.append(try JSONSerialization.jsonObject(with: encoder.encode(entry), options: [.fragmentsAllowed]))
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
