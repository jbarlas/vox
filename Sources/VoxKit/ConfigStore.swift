import Foundation

/// Reads and writes the shared config document.
///
/// Writes are atomic so a menu bar app save can never leave a half-written file
/// for a concurrently running `vox record`, and read-modify-write cycles
/// (`update`, `withLock`) hold a cross-process lock so the app and the CLI
/// cannot clobber each other's changes.
public final class ConfigStore {
    public let paths: VoxPaths
    private let fileManager: FileManager

    public init(paths: VoxPaths = VoxPaths(), fileManager: FileManager = .default) {
        self.paths = paths
        self.fileManager = fileManager
    }

    public var configExists: Bool {
        fileManager.fileExists(atPath: paths.configFile.path)
    }

    /// Loads the config, falling back to defaults when no file exists yet, so
    /// the CLI works before `vox config init` has ever run.
    public func load() throws -> VoxConfig {
        guard configExists else { return VoxConfig() }
        let data: Data
        do {
            data = try Data(contentsOf: paths.configFile)
        } catch {
            throw VoxError.config(
                "Could not read config at \(paths.configFile.path)",
                detail: error.localizedDescription
            )
        }
        let config: VoxConfig
        do {
            config = try VoxJSON.decoder().decode(VoxConfig.self, from: data)
        } catch {
            throw VoxError.config(
                "Config at \(paths.configFile.path) is not valid Vox JSON",
                detail: String(describing: error)
            )
        }
        try config.validate()
        return config
    }

    public func save(_ config: VoxConfig) throws {
        try config.validate()
        try paths.createSupportDirectories()
        var data = try VoxJSON.encoder(pretty: true).encode(config)
        data = try carryingOverUnreadable(into: data)
        do {
            // Atomic so a crash mid-write cannot leave the app and the CLI
            // sharing a truncated config.
            try data.write(to: paths.configFile, options: .atomic)
        } catch {
            throw VoxError.config(
                "Could not write config to \(paths.configFile.path)",
                detail: error.localizedDescription
            )
        }
    }

    /// Carries over what this build can't read from the file on disk, so a
    /// save never deletes it:
    /// - top-level keys this build doesn't know (e.g. a setting written by a
    ///   newer Vox, read by an older `vox` on `$PATH`);
    /// - `app_modes` entries it skips (`AppModeRule.unreadableEntries`), put
    ///   back unchanged after the rules it writes. A second rule for an app
    ///   is kept only while that app still has a rule: once the rule is
    ///   removed (or its mode deleted), the duplicate goes too, or it would
    ///   become the rule and undo the removal. A whole `app_modes` value that
    ///   isn't a list is kept as is when there are no rules to write,
    ///   otherwise appended to the `app_modes_unreadable` list.
    /// A key this build knows is otherwise written as this build has it,
    /// including leaving it out. With nothing to carry over the encoded bytes
    /// are returned unchanged.
    static let onDeviceEndpointsKey = "on_device_endpoints"

    private func carryingOverUnreadable(into encoded: Data) throws -> Data {
        guard let existing = try? Data(contentsOf: paths.configFile),
            let old = try? JSONSerialization.jsonObject(with: existing) as? [String: Any],
            var merged = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        else { return encoded }
        var changed = false
        for (key, value) in old where !VoxConfig.knownJSONKeys.contains(key) && merged[key] == nil {
            merged[key] = value
            changed = true
        }
        if let oldRules = old[Self.appModesKey], !(oldRules is NSNull) {
            let skipped = AppModeRule.unreadableEntries(inRawValue: oldRules)
            if skipped.contains(where: { $0.index == nil }) {
                if merged[Self.appModesKey] == nil {
                    merged[Self.appModesKey] = oldRules
                } else {
                    // A list, so a second moved value never replaces the first.
                    var aside: [Any]
                    switch merged[Self.appModesUnreadableKey] {
                    case nil, is NSNull: aside = []
                    case let list as [Any]: aside = list
                    case let other?: aside = [other]
                    }
                    aside.append(oldRules)
                    merged[Self.appModesUnreadableKey] = aside
                }
                changed = true
            } else if let list = oldRules as? [Any], !skipped.isEmpty {
                var rules = merged[Self.appModesKey] as? [Any] ?? []
                let ruled = Set(rules.compactMap { (($0 as? [String: Any])?["bundle_id"] as? String)?.lowercased() })
                let kept = skipped.filter { entry in
                    guard let index = entry.index, list.indices.contains(index) else { return false }
                    guard let repeated = entry.repeats else { return true }
                    return ruled.contains(repeated.lowercased())
                }
                if !kept.isEmpty {
                    rules += kept.compactMap(\.index).map { list[$0] }
                    merged[Self.appModesKey] = rules
                    changed = true
                }
            }
        }
        // `llm.on_device_endpoints` entries that aren't strings (decoded
        // leniently, so skipped) go back after the ones this build writes,
        // while the list is still there: clearing it clears them too.
        if let oldLLM = old["llm"] as? [String: Any], let oldList = oldLLM[Self.onDeviceEndpointsKey] as? [Any],
            var llm = merged["llm"] as? [String: Any], let list = llm[Self.onDeviceEndpointsKey] as? [Any]
        {
            let skipped = oldList.filter { !($0 is String) }
            if !skipped.isEmpty {
                llm[Self.onDeviceEndpointsKey] = list + skipped
                merged["llm"] = llm
                changed = true
            }
        }
        // `app_profiles`: keep fields a newer build added to an entry, and
        // entries this build can't read (`AppOutputRule.carryOver`).
        if let oldProfiles = old[Self.appProfilesKey], !(oldProfiles is NSNull) {
            let carried = AppOutputRule.carryOver(old: oldProfiles, new: merged[Self.appProfilesKey])
            if !Self.sameJSON(carried, merged[Self.appProfilesKey]) {
                merged[Self.appProfilesKey] = carried
                changed = true
            }
        }
        guard changed else { return encoded }
        return try JSONSerialization.data(
            withJSONObject: merged, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    static let appModesKey = "app_modes"
    static let appProfilesKey = "app_profiles"

    private static func sameJSON(_ a: Any?, _ b: Any?) -> Bool {
        func bytes(_ value: Any?) -> Data? {
            guard let value else { return nil }
            return try? JSONSerialization.data(withJSONObject: ["v": value], options: [.sortedKeys])
        }
        return bytes(a) == bytes(b)
    }
    static let appModesUnreadableKey = "app_modes_unreadable"

    /// The `app_modes` entries in config.json that Vox skips (and keeps in
    /// the file), for the App modes pane and `vox modes app`.
    public func unreadableAppModeEntries() -> [AppModeRule.Unreadable] {
        guard let data = try? Data(contentsOf: paths.configFile),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        var entries: [AppModeRule.Unreadable] = []
        if let value = object[Self.appModesKey], !(value is NSNull) {
            entries = AppModeRule.unreadableEntries(inRawValue: value)
        }
        if let aside = object[Self.appModesUnreadableKey], !(aside is NSNull) {
            let count = (aside as? [Any])?.count ?? 1
            entries.append(AppModeRule.Unreadable(
                index: nil,
                message: "\(Self.appModesUnreadableKey) holds \(count == 1 ? "a value" : "\(count) values") moved out of app_modes"
            ))
        }
        return entries
    }

    private static let backupTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// Moves an unreadable config aside, returning where it went. Callers do
    /// this before writing over a file they could not parse, so hand-edited
    /// settings survive a syntax error.
    @discardableResult
    public func quarantineUnreadableFile() throws -> URL? {
        guard configExists else { return nil }
        // Timestamped: a second bad config must not erase the first recovery
        // copy, which may be the one the user actually wants back.
        let directory = paths.configFile.deletingLastPathComponent()
        let stamp = Self.backupTimestamp.string(from: Date())
        var backup = directory.appendingPathComponent("config.invalid-\(stamp).json")
        var suffix = 2
        while fileManager.fileExists(atPath: backup.path) {
            backup = directory.appendingPathComponent("config.invalid-\(stamp)-\(suffix).json")
            suffix += 1
        }
        do {
            try fileManager.moveItem(at: paths.configFile, to: backup)
        } catch {
            throw VoxError.config(
                "Could not move the unreadable config aside",
                detail: error.localizedDescription
            )
        }
        return backup
    }

    /// Creates a starter config. Returns `false` when one already existed and
    /// `force` was not requested, which keeps `make setup` idempotent.
    @discardableResult
    public func initializeIfNeeded(force: Bool = false, model: String? = nil) throws -> Bool {
        if configExists && !force { return false }
        var config = VoxConfig()
        if let model {
            guard ModelCatalog.model(id: model) != nil else {
                throw VoxError.config(
                    "Unknown model '\(model)'",
                    detail: "Known models: \(ModelCatalog.all.map(\.id).joined(separator: ", "))"
                )
            }
            config.model = model
        }
        try save(config)
        return true
    }

    /// Runs `body` while holding the cross-process config lock, so a
    /// load-mutate-save sequence spread over several calls (the app's Settings
    /// path, which also has to handle an unreadable file) cannot interleave
    /// with a `vox config set` in another process.
    ///
    /// Reentrant: `update` and `save` may be called inside `body`.
    public func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileLock.withLock(at: paths.configLockFile, body)
    }

    /// Like `update`, but says apart a file that can't be read: then it
    /// throws `UnreadableConfigError` and writes nothing, so a hand-edit
    /// mistake (or a file from a newer Vox) is never replaced with defaults.
    /// A missing file is fine: `load` gives defaults and this creates it.
    public func updateIfReadable(_ mutate: (inout VoxConfig) throws -> Void) throws -> VoxConfig {
        try withLock {
            var config: VoxConfig
            do {
                config = try load()
            } catch {
                throw UnreadableConfigError(path: paths.configFile.path, underlying: error)
            }
            try mutate(&config)
            try save(config)
            return config
        }
    }

    public func update(_ mutate: (inout VoxConfig) throws -> Void) throws -> VoxConfig {
        try withLock {
            var config = try load()
            try mutate(&config)
            try save(config)
            return config
        }
    }
}

/// config.json exists but can't be read or parsed. Nothing was written.
public struct UnreadableConfigError: Error, CustomStringConvertible {
    public let path: String
    public let underlying: Error

    public var reason: String {
        underlying.localizedDescription
    }

    public var description: String {
        "Vox can't read \(path), so it isn't saving changes over it. Fix the file (or move it aside), then reload. \(reason)"
    }
}
