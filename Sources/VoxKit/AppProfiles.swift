import Foundation

/// Per-app settings beyond the mode, stored in config.json's top-level
/// `app_profiles` list: what happens after dictating (paste, copy only, or
/// neither) and whether a paste puts the clipboard back.
///
/// Where each per-app setting lives, and why:
/// - **mode**: `app_modes` (`AppModeRule`), unchanged, so every older Vox and
///   `vox` CLI still reads and writes it.
/// - **output and restore clipboard**: here. A new top-level key, because an
///   older build keeps top-level keys it doesn't know (`ConfigStore.save`) but
///   drops unknown fields inside a known entry: an `output` added to
///   `app_modes` entries would be erased by the first old build to save.
/// - **privacy** (keep in history, count in Insights): `insights.excluded_apps`
///   (`AppExclusion`), unchanged. Moving it would let an older build, which
///   wouldn't see the moved rule, keep history for an app the user excluded.
///
/// `AppProfile` is the merged view of all three for one app, which the Apps
/// pane shows and edits. Nothing needs migrating: an existing `app_modes` rule
/// is already a profile with only its mode set.
public struct AppOutputRule: Codable, Sendable, Equatable, Identifiable {
    public var bundleId: String
    public var appName: String?
    /// `nil`: same as the default (`output.destination`).
    public var output: AppOutput?
    /// `nil`: same as the default (`output.restore_clipboard_after_paste`).
    public var restoreClipboard: Bool?

    public var id: String { bundleId.lowercased() }

    public init(bundleId: String, appName: String? = nil, output: AppOutput? = nil, restoreClipboard: Bool? = nil) {
        self.bundleId = bundleId
        self.appName = appName
        self.output = output
        self.restoreClipboard = restoreClipboard
    }

    enum CodingKeys: String, CodingKey {
        case bundleId, appName, output, restoreClipboard
    }

    /// The JSON keys this build writes for an entry; any other key in an
    /// entry (a newer Vox's per-app setting) is kept on save.
    public static let knownJSONKeys: Set<String> = ["bundle_id", "app_name", "output", "restore_clipboard"]

    /// An unknown `output` value (a newer build's, or a typo) reads as "same
    /// as default" rather than failing the entry; it's kept in the file.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleId = try container.decode(String.self, forKey: .bundleId)
        appName = try? container.decodeIfPresent(String.self, forKey: .appName)
        output = (try? container.decodeIfPresent(String.self, forKey: .output)).flatMap(AppOutput.init(rawValue:))
        restoreClipboard = try? container.decodeIfPresent(Bool.self, forKey: .restoreClipboard)
    }

    public var isEmpty: Bool { output == nil && restoreClipboard == nil }

    /// Reads `app_profiles` one entry at a time, like `app_modes`: an entry
    /// that doesn't parse, has no bundle id, or repeats an app is skipped
    /// (and kept in the file by `ConfigStore.save`).
    static func decodeLeniently<Key: CodingKey>(from container: KeyedDecodingContainer<Key>, forKey key: Key) -> [AppOutputRule]? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true,
            var list = try? container.nestedUnkeyedContainer(forKey: key)
        else { return nil }
        var rules: [AppOutputRule] = []
        var seen = Set<String>()
        while !list.isAtEnd {
            guard let rule = try? list.decode(AppOutputRule.self) else {
                _ = try? list.decode(Skip.self)
                continue
            }
            let bundleId = rule.bundleId.trimmingCharacters(in: .whitespaces)
            guard !bundleId.isEmpty, seen.insert(bundleId.lowercased()).inserted else { continue }
            var kept = rule
            kept.bundleId = bundleId
            rules.append(kept)
        }
        return rules.isEmpty ? nil : rules
    }

    private struct Skip: Decodable {
        init(from decoder: Decoder) throws {}
    }

    /// The `app_profiles` value to write: this build's entries, each with any
    /// keys it doesn't know copied from the same app's entry on disk, followed
    /// by on-disk entries this build couldn't read (kept unchanged unless the
    /// app now has an entry). Works on decoded JSON, so it's independent of
    /// the encoder.
    /// Whether this build understands `value` in the known field `field`.
    static func canRead(_ value: Any, as field: String) -> Bool {
        switch field {
        case "output": return (value as? String).flatMap(AppOutput.init(rawValue:)) != nil
        case "restore_clipboard":
            // JSONSerialization gives NSNumber for both bools and numbers.
            guard let number = value as? NSNumber else { return false }
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        default: return true
        }
    }

    public static func carryOver(old: Any?, new: Any?) -> Any? {
        guard let oldList = old as? [Any] else { return new }
        var newList = (new as? [Any]) ?? []
        func key(_ entry: Any) -> String? {
            ((entry as? [String: Any])?["bundle_id"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased()
        }
        let readable = Set(newList.compactMap(key))
        var oldByApp: [String: [String: Any]] = [:]
        for entry in oldList {
            if let dict = entry as? [String: Any], let app = key(dict), oldByApp[app] == nil { oldByApp[app] = dict }
        }
        for index in newList.indices {
            guard var dict = newList[index] as? [String: Any], let app = key(dict), let previous = oldByApp[app] else { continue }
            for (field, value) in previous where dict[field] == nil {
                // A field this build doesn't know, or a known field holding a
                // value it can't read (a newer build's `output`): kept. A
                // value this build read and the user cleared stays cleared.
                if !knownJSONKeys.contains(field) || !Self.canRead(value, as: field) {
                    dict[field] = value
                }
            }
            newList[index] = dict
        }
        // Entries this build skipped: not a dict, no bundle id, or a value it
        // can't decode. Kept as they were, unless their app has an entry now.
        for entry in oldList {
            let app = key(entry)
            if let app, readable.contains(app) { continue }
            if let app, newList.contains(where: { key($0) == app }) { continue }
            if let dict = entry as? [String: Any], app != nil,
                let data = try? JSONSerialization.data(withJSONObject: dict),
                (try? VoxJSON.decoder().decode(AppOutputRule.self, from: data)) != nil
            {
                // Readable, but this build removed it: stays removed.
                continue
            }
            newList.append(entry)
        }
        return newList.isEmpty ? nil : newList
    }
}

/// What happens to the text after a dictation in one app. Stored with
/// `OutputConfig.Destination`'s spelling, so config.json reads the same.
public enum AppOutput: String, Codable, Sendable, CaseIterable {
    /// Paste into the app (`autoPaste`).
    case paste = "autoPaste"
    /// Put it on the clipboard only.
    case copy = "clipboard"
    /// Neither: keep it in History (and the menu bar's last dictation).
    /// Not `none`, which `Optional` would swallow: `output: .none` means nil.
    case neither = "none"

    public var destination: OutputConfig.Destination {
        switch self {
        case .paste: return .autoPaste
        case .copy: return .clipboard
        case .neither: return .none
        }
    }

    public init?(destination: OutputConfig.Destination) {
        switch destination {
        case .autoPaste: self = .paste
        case .clipboard: self = .copy
        case .none: self = .neither
        case .stdout, .json: return nil
        }
    }

    public var title: String {
        switch self {
        case .paste: return "Paste"
        case .copy: return "Copy only"
        case .neither: return "Don't paste or copy"
        }
    }

    /// For `vox modes app output`.
    public init?(cliName: String) {
        switch cliName.lowercased() {
        case "paste", "autopaste", "auto-paste": self = .paste
        case "copy", "clipboard", "copy-only": self = .copy
        case "none", "neither": self = .neither
        default: return nil
        }
    }

    public var cliName: String {
        switch self {
        case .paste: return "paste"
        case .copy: return "copy"
        case .neither: return "none"
        }
    }
}

/// Everything Vox does differently in one app: the merged view of its mode
/// rule, output rule and privacy rule. Any field left `nil` (or `false` for
/// privacy) is "same as default".
public struct AppProfile: Sendable, Equatable, Identifiable {
    public var bundleId: String
    public var appName: String?
    public var mode: String?
    public var output: AppOutput?
    public var restoreClipboard: Bool?
    public var excludeFromInsights: Bool
    public var skipSessionHistory: Bool

    public var id: String { bundleId.lowercased() }
    public var displayName: String { appName ?? bundleId }

    /// Nothing set: the app behaves exactly like any other app.
    public var isDefault: Bool {
        mode == nil && output == nil && restoreClipboard == nil && !excludeFromInsights && !skipSessionHistory
    }
}

/// How one dictation's text is delivered, after the app's profile.
public struct ResolvedOutput: Sendable, Equatable {
    public var destination: OutputConfig.Destination
    public var restoreClipboard: Bool
    /// The app whose profile changed the destination from the default, for
    /// the HUD ("Brave Browser: copy only"); `nil` when it's the default.
    public var changedBy: String?
}

extension VoxConfig {
    public var appOutputRules: [AppOutputRule] { appProfiles ?? [] }

    public func appOutputRule(for bundleId: String?) -> AppOutputRule? {
        guard let bundleId, !bundleId.isEmpty else { return nil }
        return appOutputRules.first { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame }
    }

    /// Every app with any per-app setting, in a stable order: apps with a
    /// mode (in `app_modes` order), then apps with only output settings, then
    /// apps with only privacy rules.
    public var appProfileList: [AppProfile] {
        var order: [String] = []
        var names: [String: (bundleId: String, name: String?)] = [:]
        func note(_ bundleId: String, _ name: String?) {
            let key = bundleId.lowercased()
            if names[key] == nil {
                order.append(key)
                names[key] = (bundleId, name)
            } else if names[key]?.name == nil, let name {
                names[key]?.name = name
            }
        }
        appModeRules.forEach { note($0.bundleId, $0.appName) }
        appOutputRules.forEach { note($0.bundleId, $0.appName) }
        insightsSettings.exclusions.forEach { note($0.bundleID, $0.name) }
        return order.compactMap { key in
            guard let entry = names[key] else { return nil }
            return appProfile(for: entry.bundleId, name: entry.name)
        }
    }

    public func appProfile(for bundleId: String?, name: String? = nil) -> AppProfile? {
        guard let bundleId, !bundleId.isEmpty else { return nil }
        let modeRule = appModeRule(for: bundleId)
        let outputRule = appOutputRule(for: bundleId)
        let exclusion = insightsSettings.exclusion(for: bundleId)
        guard modeRule != nil || outputRule != nil || exclusion != nil else { return nil }
        return AppProfile(
            bundleId: modeRule?.bundleId ?? outputRule?.bundleId ?? exclusion?.bundleID ?? bundleId,
            appName: name ?? modeRule?.appName ?? outputRule?.appName ?? exclusion?.name,
            mode: modeRule?.mode,
            output: outputRule?.output,
            restoreClipboard: outputRule?.restoreClipboard,
            excludeFromInsights: exclusion?.excludeFromInsights == true,
            skipSessionHistory: exclusion?.skipSessionHistory == true
        )
    }

    /// The delivery for a dictation into `bundleId`. The app's rule applies
    /// only to the app's own outputs (paste, copy, neither); `stdout`/`json`
    /// (the CLI's) are never changed by it.
    public func resolvedOutput(for bundleId: String?, default destination: OutputConfig.Destination? = nil) -> ResolvedOutput {
        let base = destination ?? output.destination
        let rule = appOutputRule(for: bundleId)
        let restore = rule?.restoreClipboard ?? output.restoresClipboardAfterPaste
        guard base != .stdout, base != .json, let override = rule?.output, override.destination != base else {
            return ResolvedOutput(destination: base, restoreClipboard: restore, changedBy: nil)
        }
        let name = rule?.appName ?? appModeRule(for: bundleId)?.appName ?? bundleId
        return ResolvedOutput(destination: override.destination, restoreClipboard: restore, changedBy: name)
    }

    /// Adds an app to the list with nothing set yet, so its row can be
    /// opened and edited. Does nothing if it already has any setting.
    public mutating func addAppProfile(bundleId: String, appName: String?) throws {
        let bundleId = try Self.checkedProfileBundleId(bundleId)
        guard appProfile(for: bundleId) == nil else { return }
        appProfiles = appOutputRules + [AppOutputRule(bundleId: bundleId, appName: appName)]
    }

    /// Sets an app's output rule. `nil` for both fields clears the rule but
    /// keeps the app listed (an empty entry) while it has no other setting.
    public mutating func setAppOutput(bundleId: String, appName: String?, output: AppOutput?, restoreClipboard: Bool?) throws {
        let bundleId = try Self.checkedProfileBundleId(bundleId)
        var rules = appOutputRules
        let existing = rules.firstIndex { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame }
        let rule = AppOutputRule(
            bundleId: existing.map { rules[$0].bundleId } ?? bundleId,
            appName: appName ?? existing.flatMap { rules[$0].appName } ?? appModeRule(for: bundleId)?.appName,
            output: output,
            restoreClipboard: restoreClipboard
        )
        if let existing { rules[existing] = rule } else { rules.append(rule) }
        appProfiles = rules
    }

    /// Clears an app's mode and output settings. Its privacy rule, if any,
    /// stays (and so does its row): turning privacy off is its own choice.
    /// Returns whether anything was removed.
    @discardableResult
    public mutating func removeAppProfile(bundleId: String) -> Bool {
        let removedMode = removeAppMode(bundleId: bundleId)
        let before = appOutputRules.count
        let rules = appOutputRules.filter { $0.bundleId.caseInsensitiveCompare(bundleId) != .orderedSame }
        appProfiles = rules.isEmpty ? nil : rules
        return removedMode || rules.count != before
    }

    /// Sets an app's privacy rule (`insights.excluded_apps`). Both off removes it.
    public mutating func setAppPrivacy(bundleId: String, appName: String?, excludeFromInsights: Bool, skipSessionHistory: Bool) throws {
        let bundleId = try Self.checkedProfileBundleId(bundleId)
        var settings = insights ?? .default
        var list = settings.excludedApps ?? []
        let existing = list.firstIndex { $0.bundleID.caseInsensitiveCompare(bundleId) == .orderedSame }
        let rule = AppExclusion(
            bundleID: existing.map { list[$0].bundleID } ?? bundleId,
            name: appName ?? existing.flatMap { list[$0].name },
            excludeFromInsights: excludeFromInsights,
            skipSessionHistory: skipSessionHistory
        )
        if let existing { list[existing] = rule } else { list.append(rule) }
        list.removeAll { $0.excludeFromInsights != true && $0.skipSessionHistory != true }
        settings.excludedApps = list.isEmpty ? nil : list
        insights = settings
        // Keep the row: an app whose only setting was privacy stays listed
        // with an empty entry until it's removed.
        if !excludeFromInsights, !skipSessionHistory, appProfile(for: bundleId) == nil {
            try addAppProfile(bundleId: bundleId, appName: appName)
        }
    }

    private static func checkedProfileBundleId(_ bundleId: String) throws -> String {
        let bundleId = bundleId.trimmingCharacters(in: .whitespaces)
        guard !bundleId.isEmpty else { throw VoxError.config("An app setting needs the app's bundle id") }
        guard bundleId.caseInsensitiveCompare(AppModeRule.voxBundleId) != .orderedSame else {
            throw VoxError.config("Vox itself can't have app settings", detail: "Dictating with Vox in front uses the defaults.")
        }
        return bundleId
    }
}
