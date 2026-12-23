import Foundation

/// A per-app mode: when `bundleId` is the app in front as a dictation
/// starts, Vox uses `mode` instead of `default_mode`.
///
/// Spelled `bundleId`, not `bundleID`: Vox's snake_case JSON writes either as
/// `bundle_id` but reads it back as `bundleId` (see `VoxJSON`).
public struct AppModeRule: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var bundleId: String
    /// The app's name when the rule was made, for display when the app is
    /// no longer installed.
    public var appName: String?
    public var mode: String

    public var id: String { bundleId.lowercased() }

    /// Vox's own app. It can't have a rule: with Vox in front the text goes
    /// into Vox, and that uses the default mode.
    public static let voxBundleId = "ai.vox.Vox"

    public init(bundleId: String, appName: String? = nil, mode: String) {
        self.bundleId = bundleId
        self.appName = appName
        self.mode = mode
    }

    /// An `app_modes` entry Vox couldn't use. `index` is its position in
    /// the list, or `nil` when `app_modes` wasn't a list at all.
    public struct Unreadable: Sendable, Equatable {
        public var index: Int?
        public var message: String
        /// Set when the entry is a readable rule for an app that already has
        /// one (superseded, not broken): the bundle id it repeats.
        public var repeats: String?

        public init(index: Int?, message: String, repeats: String? = nil) {
            self.index = index
            self.message = message
            self.repeats = repeats
        }
    }

    /// Reads `app_modes` one rule at a time, so a hand-edited or
    /// future-version entry that doesn't parse is skipped instead of making
    /// the whole config unreadable. Also skipped: a rule with an empty bundle
    /// id or mode, and a second rule for the same app (case-insensitive; the
    /// first wins). A value that isn't a list is ignored. Each skip is
    /// reported through `onDrop`. Skipped entries stay in config.json:
    /// `ConfigStore.save` writes them back unchanged.
    static func decodeLeniently<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>, forKey key: Key,
        onDrop: (Unreadable) -> Void = AppModeRule.logDrop
    ) -> [AppModeRule]? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else { return nil }
        guard var list = try? container.nestedUnkeyedContainer(forKey: key) else {
            onDrop(Unreadable(index: nil, message: "app_modes is not a list"))
            return nil
        }
        var rules: [AppModeRule] = []
        var seen = Set<String>()
        while !list.isAtEnd {
            let position = list.currentIndex
            guard let rule = try? list.decode(AppModeRule.self) else {
                // A failed decode doesn't advance the container; skip the value.
                _ = try? list.decode(SkippedValue.self)
                onDrop(Unreadable(index: position, message: "entry \(position + 1) is not a valid rule"))
                continue
            }
            let bundleId = rule.bundleId.trimmingCharacters(in: .whitespaces)
            let mode = rule.mode.trimmingCharacters(in: .whitespaces)
            guard !bundleId.isEmpty, !mode.isEmpty else {
                onDrop(Unreadable(index: position, message: "entry \(position + 1) has no app or no mode"))
                continue
            }
            guard seen.insert(bundleId.lowercased()).inserted else {
                onDrop(Unreadable(
                    index: position, message: "entry \(position + 1) repeats \(bundleId); the first is used",
                    repeats: bundleId
                ))
                continue
            }
            rules.append(AppModeRule(bundleId: bundleId, appName: rule.appName, mode: mode))
        }
        return rules.isEmpty ? nil : rules
    }

    /// The entries of a raw `app_modes` value (as found in config.json) that
    /// Vox skips, in order.
    public static func unreadableEntries(inRawValue value: Any) -> [Unreadable] {
        guard let data = try? JSONSerialization.data(withJSONObject: ["app_modes": value], options: [.fragmentsAllowed]),
            let probe = try? VoxJSON.decoder().decode(UnreadableProbe.self, from: data)
        else { return [] }
        return probe.drops
    }

    private struct UnreadableProbe: Decodable {
        var drops: [Unreadable] = []
        enum CodingKeys: String, CodingKey { case appModes }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            var drops: [Unreadable] = []
            _ = AppModeRule.decodeLeniently(from: container, forKey: .appModes) { drops.append($0) }
            self.drops = drops
        }
    }

    static func logDrop(_ drop: Unreadable) {
        FileHandle.standardError.write(Data("vox: config.json: app_modes: \(drop.message); ignoring it (kept in the file)\n".utf8))
    }

    /// Decodes (and discards) any JSON value.
    private struct SkippedValue: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

/// A mode picked in the menu bar's Mode menu for one dictation.
///
/// It applies to the next dictation in the app it was picked for, and only
/// for `lifetime` after it was picked: a pick made and forgotten must not
/// change a dictation hours later, or in another app.
public struct ModePick: Sendable, Equatable {
    public static let lifetime: TimeInterval = 10 * 60

    public var mode: String
    /// The app the Mode menu showed when the pick was made; `nil` when it
    /// showed none, and then the pick applies wherever the dictation goes.
    public var appBundleId: String?
    public var madeAt: Date

    public init(mode: String, appBundleId: String?, madeAt: Date = Date()) {
        self.mode = mode
        self.appBundleId = appBundleId
        self.madeAt = madeAt
    }

    public var expiresAt: Date { madeAt.addingTimeInterval(Self.lifetime) }

    /// The picked mode, if the pick still applies to a dictation into
    /// `bundleId` at `now`.
    public func mode(forApp bundleId: String?, at now: Date = Date()) -> String? {
        guard now >= madeAt, now < expiresAt else { return nil }
        if let appBundleId {
            guard let bundleId, appBundleId.caseInsensitiveCompare(bundleId) == .orderedSame else { return nil }
        }
        return mode
    }
}

/// Which mode a dictation uses, and why.
///
/// Order: a one-shot pick for this dictation (the popover's Mode menu), then
/// the rule for the app in front, then `default_mode`. A rule whose mode no
/// longer exists is skipped rather than failing the dictation.
/// The app a dictation is for. It is resolved once, when the dictation
/// starts, and that one app decides both the app mode and the per-app privacy
/// rules (session history, recordings, stats). They must never disagree: an
/// app whose mode applies also gets its exclusions.
public enum DictationTarget {
    /// - `frontmost`: the app in front when the dictation started; `nil`
    ///   when that was Vox itself.
    /// - `lastExternal`: the last app before Vox, which a menu-bar start
    ///   pastes into.
    ///
    /// A hotkey start uses `frontmost` only. With Vox in front the text goes
    /// into Vox, so no app's rules apply. A menu-bar start (the popover, or
    /// a right-click on the status item) uses `frontmost`, or else
    /// `lastExternal`.
    public static func resolve(source: InsightsSource, frontmost: AppRef?, lastExternal: AppRef?) -> AppRef? {
        source == .hotkey ? frontmost : (frontmost ?? lastExternal)
    }
}

public struct ModeResolution: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        case picked
        case appRule(AppModeRule)
        case defaultMode
    }

    public var mode: String
    public var reason: Reason

    public static func resolve(config: VoxConfig, picked: String?, appBundleId: String?) -> ModeResolution {
        if let picked, let mode = config.mode(named: picked) {
            return ModeResolution(mode: mode.name, reason: .picked)
        }
        if let rule = config.appModeRule(for: appBundleId), let mode = config.mode(named: rule.mode) {
            return ModeResolution(mode: mode.name, reason: .appRule(rule))
        }
        return ModeResolution(mode: config.defaultMode, reason: .defaultMode)
    }
}

extension VoxConfig {
    public var appModeRules: [AppModeRule] { appModes ?? [] }

    public func appModeRule(for bundleId: String?) -> AppModeRule? {
        guard let bundleId, !bundleId.isEmpty else { return nil }
        return appModeRules.first { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame }
    }

    /// Adds or replaces the rule for `bundleId` (one rule per app).
    public mutating func setAppMode(bundleId: String, appName: String?, mode modeName: String) throws {
        let bundleId = bundleId.trimmingCharacters(in: .whitespaces)
        guard !bundleId.isEmpty else { throw VoxError.config("An app mode needs the app's bundle id") }
        guard bundleId.caseInsensitiveCompare(AppModeRule.voxBundleId) != .orderedSame else {
            throw VoxError.config(
                "Vox itself can't have an app mode",
                detail: "Dictating with Vox in front uses the default mode."
            )
        }
        guard let mode = mode(named: modeName) else {
            throw VoxError.config("Unknown mode '\(modeName)'", detail: "Defined modes: \(modes.map(\.name).joined(separator: ", "))")
        }
        var rules = appModeRules
        // Re-setting an app keeps its rule's bundle id as first stored.
        let existing = appModeRule(for: bundleId)
        let rule = AppModeRule(
            bundleId: existing?.bundleId ?? bundleId, appName: appName ?? existing?.appName, mode: mode.name
        )
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            rules.append(rule)
        }
        appModes = rules
    }

    /// Removes the rule for `bundleId`; returns whether there was one.
    @discardableResult
    public mutating func removeAppMode(bundleId: String) -> Bool {
        let bundleId = bundleId.trimmingCharacters(in: .whitespaces)
        let before = appModeRules.count
        let rules = appModeRules.filter { $0.bundleId.caseInsensitiveCompare(bundleId) != .orderedSame }
        appModes = rules.isEmpty ? nil : rules
        return rules.count != before
    }

    /// Keeps rules pointing at a mode that was renamed.
    mutating func renameAppModes(from oldName: String, to newName: String) {
        guard var rules = appModes else { return }
        for index in rules.indices where rules[index].mode.caseInsensitiveCompare(oldName) == .orderedSame {
            rules[index].mode = newName
        }
        appModes = rules
    }

    /// Drops rules pointing at a mode that was removed: those apps go back
    /// to the default mode.
    mutating func dropAppModes(using name: String) {
        guard let rules = appModes else { return }
        let kept = rules.filter { $0.mode.caseInsensitiveCompare(name) != .orderedSame }
        appModes = kept.isEmpty ? nil : kept
    }
}

/// Apps ranked by how often the user dictated into them, for the App modes
/// pane's Add app menu. Rows without a bundle id (popover dictations,
/// backfilled history) are skipped.
public struct AppUsage: Sendable, Equatable {
    public var app: AppRef
    public var bundleId: String
    public var dictations: Int

    public init(app: AppRef, bundleId: String, dictations: Int) {
        self.app = app
        self.bundleId = bundleId
        self.dictations = dictations
    }

    public static func ranked(_ rows: [InsightsRow], since: Date? = nil, excluding: Set<String> = []) -> [AppUsage] {
        let excluded = Set(excluding.map { $0.lowercased() })
        var counts: [String: (app: AppRef, bundleId: String, count: Int, last: Date)] = [:]
        for row in rows {
            guard let bundleId = row.app?.bundleID, !bundleId.isEmpty, let app = row.app else { continue }
            if let since, row.startedAt < since { continue }
            let key = bundleId.lowercased()
            guard !excluded.contains(key) else { continue }
            var entry = counts[key] ?? (app, bundleId, 0, row.startedAt)
            entry.count += 1
            // Latest name wins (an app can be renamed).
            if row.startedAt >= entry.last {
                entry.last = row.startedAt
                if app.name != nil { entry.app = app }
            }
            counts[key] = entry
        }
        return counts.values
            .sorted { $0.count != $1.count ? $0.count > $1.count : ($0.app.name ?? $0.bundleId) < ($1.app.name ?? $1.bundleId) }
            .map { AppUsage(app: $0.app, bundleId: $0.bundleId, dictations: $0.count) }
    }
}
