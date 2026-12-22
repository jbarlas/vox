import XCTest

@testable import VoxKit

/// Per-app modes: which mode a dictation uses, and how rules are kept.
/// Synthetic bundle ids; config files live in a throwaway directory.
final class AppModesTests: XCTestCase {
    private func config() -> VoxConfig {
        var config = VoxConfig()
        config.defaultMode = "smooth"
        config.modes.append(ModeDefinition(name: "Memo", kind: .llm, prompt: "Write a memo."))
        return config
    }

    func testResolutionOrderPickedThenAppRuleThenDefault() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Terminal", appName: "Terminal", mode: "raw")

        XCTAssertEqual(ModeResolution.resolve(config: config, picked: nil, appBundleId: "com.example.Notes"),
                       ModeResolution(mode: "smooth", reason: .defaultMode))
        let ruled = ModeResolution.resolve(config: config, picked: nil, appBundleId: "com.example.terminal")
        XCTAssertEqual(ruled.mode, "raw", "bundle ids compare case-insensitively")
        guard case .appRule(let rule) = ruled.reason else { return XCTFail("expected the app rule") }
        XCTAssertEqual(rule.appName, "Terminal")
        XCTAssertEqual(ModeResolution.resolve(config: config, picked: "memo", appBundleId: "com.example.Terminal"),
                       ModeResolution(mode: "Memo", reason: .picked), "a pick for this dictation beats the app rule")
        XCTAssertEqual(ModeResolution.resolve(config: config, picked: nil, appBundleId: nil).mode, "smooth")
    }

    func testUnknownModesFallBackInsteadOfFailing() {
        var config = config()
        config.appModes = [AppModeRule(bundleId: "com.example.Terminal", mode: "gone")]
        XCTAssertEqual(ModeResolution.resolve(config: config, picked: "also-gone", appBundleId: "com.example.Terminal"),
                       ModeResolution(mode: "smooth", reason: .defaultMode))
        XCTAssertNoThrow(try config.validate(), "a stale rule doesn't make the whole config invalid")
    }

    func testOneRulePerAppAndRemoval() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Mail", appName: "Mail", mode: "memo")
        try config.setAppMode(bundleId: "COM.EXAMPLE.MAIL", appName: nil, mode: "raw")
        XCTAssertEqual(config.appModeRules, [AppModeRule(bundleId: "com.example.Mail", appName: "Mail", mode: "raw")], "keeps the casing first stored")
        XCTAssertThrowsError(try config.setAppMode(bundleId: "com.example.Mail", appName: nil, mode: "nope"))
        XCTAssertTrue(config.removeAppMode(bundleId: "com.example.mail"))
        XCTAssertNil(config.appModes, "no rules is nil, so the key stays out of config.json")
        XCTAssertFalse(config.removeAppMode(bundleId: "com.example.mail"))
    }

    func testRulesFollowModeRenamesAndRemovals() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Mail", appName: "Mail", mode: "Memo")
        try config.setAppMode(bundleId: "com.example.Terminal", appName: "Terminal", mode: "raw")
        var renamed = try XCTUnwrap(config.mode(named: "Memo"))
        renamed.name = "Letter"
        try config.setMode(renamed, replacing: "Memo")
        XCTAssertEqual(config.appModeRule(for: "com.example.Mail")?.mode, "Letter")
        try config.removeMode(named: "Letter")
        XCTAssertNil(config.appModeRule(for: "com.example.Mail"), "the app goes back to the default mode")
        XCTAssertEqual(config.appModeRule(for: "com.example.Terminal")?.mode, "raw")
    }

    func testRulesRoundTripThroughConfigJSONAndOldFilesStillDecode() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Terminal", appName: "Terminal", mode: "raw")
        let data = try VoxJSON.encoder().encode(config)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"app_modes\":[{\"app_name\":\"Terminal\",\"bundle_id\":\"com.example.Terminal\",\"mode\":\"raw\"}]"), json)
        XCTAssertEqual(try VoxJSON.decoder().decode(VoxConfig.self, from: data).appModeRules, config.appModeRules)

        let old = try VoxJSON.encoder().encode(VoxConfig())
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("app_modes"))
        XCTAssertNil(try VoxJSON.decoder().decode(VoxConfig.self, from: old).appModes)
    }

    func testConfigStoreKeepsRulesInIsolatedHome() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-appmodes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(paths: VoxPaths(supportDirectory: root))
        _ = try store.update { try $0.setAppMode(bundleId: "com.example.Slack", appName: "Slack", mode: "raw") }
        XCTAssertEqual(try store.load().appModeRule(for: "com.example.Slack")?.mode, "raw")
    }

    func testAppUsageRanksMostDictatedFirstAndSkipsRuledApps() {
        let now = Date()
        func row(_ id: String?, _ name: String?, daysAgo: Double = 1) -> InsightsRow {
            InsightsRow(startedAt: now.addingTimeInterval(-daysAgo * 86_400), app: id.map { AppRef(bundleID: $0, name: name) })
        }
        let rows = [row("com.example.Notes", "Notes"), row("com.example.Slack", "Slack"), row("com.example.Slack", "Slack"),
                    row("com.example.notes", "Notes 2", daysAgo: 0.5), row("com.example.Notes", "Notes"),
                    row(nil, nil), row("com.example.Mail", "Mail", daysAgo: 40)]
        let ranked = AppUsage.ranked(rows)
        XCTAssertEqual(ranked.map(\.dictations), [3, 2, 1])
        XCTAssertEqual(ranked.first?.app.name, "Notes 2", "latest name wins")
        let recent = AppUsage.ranked(rows, since: now.addingTimeInterval(-30 * 86_400), excluding: ["com.example.SLACK"])
        XCTAssertEqual(recent.map(\.bundleId.localizedLowercase), ["com.example.notes"])
    }
}
