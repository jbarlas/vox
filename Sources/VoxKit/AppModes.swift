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

    public init(bundleId: String, appName: String? = nil, mode: String) {
        self.bundleId = bundleId
        self.appName = appName
        self.mode = mode
    }
}

/// Which mode a dictation uses, and why.
///
/// Order: a one-shot pick for this dictation (the popover's Mode menu), then
/// the rule for the app in front, then `default_mode`. A rule whose mode no
/// longer exists is skipped rather than failing the dictation.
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
        guard let mode = mode(named: modeName) else {
            throw VoxError.config("Unknown mode '\(modeName)'", detail: "Defined modes: \(modes.map(\.name).joined(separator: ", "))")
        }
        var rules = appModeRules
        let rule = AppModeRule(bundleId: bundleId, appName: appName ?? appModeRule(for: bundleId)?.appName, mode: mode.name)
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
