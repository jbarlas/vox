import XCTest

@testable import VoxKit

/// Per-app profiles: output rules in `app_profiles`, merged with `app_modes`
/// and the privacy rules, and kept safe across older and newer builds.
/// Synthetic bundle ids; config files live in a throwaway directory.
final class AppProfilesTests: XCTestCase {
    private var directory: URL!
    private var store: ConfigStore!
    private var file: URL { VoxPaths(supportDirectory: directory).configFile }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-profiles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = ConfigStore(paths: VoxPaths(supportDirectory: directory))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func config() -> VoxConfig {
        var config = VoxConfig()
        config.defaultMode = "smooth"
        config.output.destination = .autoPaste
        return config
    }

    private func write(_ json: String) throws {
        try Data(json.utf8).write(to: file)
    }

    private func raw() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    }

    // MARK: Merged view

    func testExistingModeRulesAreProfilesWithNothingToMigrate() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Term", appName: "Term", mode: "raw")
        XCTAssertEqual(config.appProfileList.map(\.bundleId), ["com.example.Term"])
        let profile = try XCTUnwrap(config.appProfile(for: "com.example.term"))
        XCTAssertEqual(profile.mode, "raw")
        XCTAssertNil(profile.output)
        XCTAssertNil(config.appProfiles, "no app_profiles entry is created just to show a mode rule")
    }

    func testListMergesModesOutputsAndPrivacyInOrder() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Term", appName: "Term", mode: "raw")
        try config.setAppOutput(bundleId: "com.example.Browser", appName: "Browser", output: .copy, restoreClipboard: nil)
        try config.setAppOutput(bundleId: "com.example.term", appName: nil, output: nil, restoreClipboard: false)
        try config.setAppPrivacy(bundleId: "com.example.Chat", appName: "Chat", excludeFromInsights: true, skipSessionHistory: false)
        let list = config.appProfileList
        XCTAssertEqual(list.map(\.displayName), ["Term", "Browser", "Chat"])
        XCTAssertEqual(list[0].restoreClipboard, false)
        XCTAssertEqual(list[1].output, .copy)
        XCTAssertTrue(list[2].excludeFromInsights)
        XCTAssertFalse(list[2].skipSessionHistory)
    }

    func testResolvedOutputFollowsTheAppAndOnlyTheAppsOutputs() throws {
        var config = config()
        try config.setAppOutput(bundleId: "com.example.Browser", appName: "Browser", output: .copy, restoreClipboard: nil)
        try config.setAppOutput(bundleId: "com.example.Safe", appName: "Safe", output: .neither, restoreClipboard: nil)
        try config.setAppOutput(bundleId: "com.example.Term", appName: "Term", output: .paste, restoreClipboard: false)
        XCTAssertEqual(config.resolvedOutput(for: "com.example.browser"), ResolvedOutput(destination: .clipboard, restoreClipboard: true, changedBy: "Browser"))
        XCTAssertEqual(config.resolvedOutput(for: "com.example.Safe").destination, .none)
        // Same as the default: nothing to call out.
        XCTAssertEqual(config.resolvedOutput(for: "com.example.Term"), ResolvedOutput(destination: .autoPaste, restoreClipboard: false, changedBy: nil))
        XCTAssertEqual(config.resolvedOutput(for: "com.example.Other"), ResolvedOutput(destination: .autoPaste, restoreClipboard: true, changedBy: nil))
        XCTAssertEqual(config.resolvedOutput(for: nil).destination, .autoPaste)
        // The CLI's stdout/json is never changed by an app rule.
        XCTAssertEqual(config.resolvedOutput(for: "com.example.Browser", default: .json).destination, .json)
    }

    func testRemoveKeepsPrivacyRules() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Chat", appName: "Chat", mode: "raw")
        try config.setAppOutput(bundleId: "com.example.Chat", appName: "Chat", output: .neither, restoreClipboard: nil)
        try config.setAppPrivacy(bundleId: "com.example.Chat", appName: "Chat", excludeFromInsights: false, skipSessionHistory: true)
        XCTAssertTrue(config.removeAppProfile(bundleId: "com.example.chat"))
        let profile = try XCTUnwrap(config.appProfile(for: "com.example.Chat"))
        XCTAssertNil(profile.mode)
        XCTAssertNil(profile.output)
        XCTAssertTrue(profile.skipSessionHistory, "removing an app's settings never turns a privacy rule off")
    }

    func testAddedAppStaysListedUntilRemoved() throws {
        var config = config()
        try config.addAppProfile(bundleId: "com.example.New", appName: "New")
        XCTAssertEqual(config.appProfileList.map(\.bundleId), ["com.example.New"])
        XCTAssertTrue(config.appProfileList[0].isDefault)
        // Turning the last privacy switch off keeps the row too.
        try config.setAppPrivacy(bundleId: "com.example.Priv", appName: "Priv", excludeFromInsights: true, skipSessionHistory: false)
        try config.setAppPrivacy(bundleId: "com.example.Priv", appName: "Priv", excludeFromInsights: false, skipSessionHistory: false)
        XCTAssertNil(config.insightsSettings.exclusion(for: "com.example.Priv"))
        XCTAssertEqual(config.appProfileList.map(\.bundleId), ["com.example.New", "com.example.Priv"])
        config.removeAppProfile(bundleId: "com.example.New")
        XCTAssertEqual(config.appProfileList.map(\.bundleId), ["com.example.Priv"])
    }

    func testVoxItselfCantHaveSettings() {
        var config = config()
        XCTAssertThrowsError(try config.setAppOutput(bundleId: AppModeRule.voxBundleId, appName: nil, output: .copy, restoreClipboard: nil))
        XCTAssertThrowsError(try config.addAppProfile(bundleId: " ", appName: nil))
    }

    // MARK: Decoding

    func testDecodesLenientlyEntryByEntry() throws {
        try write("""
        {"default_mode": "smooth", "app_profiles": [
          {"bundle_id": "com.example.A", "app_name": "A", "output": "clipboard"},
          {"bundle_id": "com.example.B", "output": "stdout"},
          {"bundle_id": "com.example.C", "output": "somethingNew", "restore_clipboard": false},
          {"app_name": "no id"},
          "not an object",
          {"bundle_id": "com.example.a", "output": "none"}
        ]}
        """)
        let config = try store.load()
        XCTAssertEqual(config.appOutputRules.map(\.bundleId), ["com.example.A", "com.example.B", "com.example.C"])
        XCTAssertEqual(config.appOutputRules[0].output, .copy)
        // stdout/json aren't app outputs; an unknown value reads as default.
        XCTAssertNil(config.appOutputRules[1].output)
        XCTAssertNil(config.appOutputRules[2].output)
        XCTAssertEqual(config.appOutputRules[2].restoreClipboard, false)
    }

    func testAppProfilesIsAKnownTopLevelKey() {
        XCTAssertTrue(VoxConfig.knownJSONKeys.contains("app_profiles"))
    }

    // MARK: Saving across builds

    func testSaveKeepsFieldsAndEntriesThisBuildCantRead() throws {
        try write("""
        {"default_mode": "smooth", "app_profiles": [
          {"bundle_id": "com.example.A", "output": "clipboard", "send_with_return": true},
          {"bundle_id": "com.example.B", "output": "somethingNew", "restore_clipboard": "maybe"},
          {"app_name": "broken"}
        ]}
        """)
        var config = try store.load()
        try config.setAppOutput(bundleId: "com.example.A", appName: "A", output: .neither, restoreClipboard: nil)
        try store.save(config)
        let profiles = try XCTUnwrap(raw()["app_profiles"] as? [[String: Any]])
        let a = try XCTUnwrap(profiles.first { $0["bundle_id"] as? String == "com.example.A" })
        XCTAssertEqual(a["output"] as? String, "none")
        XCTAssertEqual(a["send_with_return"] as? Bool, true, "a newer build's field survives an older build's save")
        // B's values this build can't read are kept, not erased.
        let b = try XCTUnwrap(profiles.first { $0["bundle_id"] as? String == "com.example.B" })
        XCTAssertEqual(b["output"] as? String, "somethingNew", "an unknown output value survives a save")
        XCTAssertEqual(b["restore_clipboard"] as? String, "maybe")
        // The entry with no bundle id is kept unchanged.
        XCTAssertTrue(profiles.contains { $0["app_name"] as? String == "broken" && $0["bundle_id"] == nil })
    }

    func testUnknownOutputIsKeptEvenAfterChangingAnotherField() throws {
        try write("""
        {"default_mode": "smooth", "app_profiles": [{"bundle_id": "com.example.B", "output": "somethingNew"}]}
        """)
        var config = try store.load()
        XCTAssertNil(config.appOutputRule(for: "com.example.B")?.output, "reads as same as default")
        try config.setAppOutput(bundleId: "com.example.B", appName: "B", output: nil, restoreClipboard: false)
        try store.save(config)
        let b = try XCTUnwrap((raw()["app_profiles"] as? [[String: Any]])?.first)
        XCTAssertEqual(b["output"] as? String, "somethingNew")
        XCTAssertEqual(b["restore_clipboard"] as? Bool, false)
    }

    func testAClearedReadableValueStaysCleared() throws {
        try write("""
        {"default_mode": "smooth", "app_profiles": [{"bundle_id": "com.example.B", "output": "clipboard", "restore_clipboard": true}]}
        """)
        var config = try store.load()
        try config.setAppOutput(bundleId: "com.example.B", appName: "B", output: nil, restoreClipboard: nil)
        try store.save(config)
        let b = (try raw()["app_profiles"] as? [[String: Any]])?.first
        XCTAssertNil(b?["output"])
        XCTAssertNil(b?["restore_clipboard"])
    }

    func testResetKeepsPrivacyRule() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Vault", appName: "Vault", mode: "raw")
        try config.setAppOutput(bundleId: "com.example.Vault", appName: "Vault", output: .copy, restoreClipboard: nil)
        try config.setAppPrivacy(bundleId: "com.example.Vault", appName: "Vault", excludeFromInsights: true, skipSessionHistory: true)
        // What the Apps pane's reset does.
        config.removeAppProfile(bundleId: "com.example.Vault")
        let profile = try XCTUnwrap(config.appProfile(for: "com.example.Vault"))
        XCTAssertTrue(profile.excludeFromInsights)
        XCTAssertTrue(profile.skipSessionHistory)
        XCTAssertNil(config.appOutputRule(for: "com.example.Vault"))
        XCTAssertFalse(config.insightsSettings.keepsSessionHistory(for: "com.example.Vault"))
        XCTAssertTrue(config.appProfileList.contains { $0.bundleId == "com.example.Vault" }, "the row stays for its privacy switches")
    }

    func testSaveDoesNotResurrectARemovedEntry() throws {
        try write("""
        {"default_mode": "smooth", "app_profiles": [{"bundle_id": "com.example.A", "output": "clipboard"}]}
        """)
        var config = try store.load()
        config.removeAppProfile(bundleId: "com.example.A")
        try store.save(config)
        XCTAssertNil(try raw()["app_profiles"])
    }

    func testOlderBuildsKeepTheirModeRulesUntouched() throws {
        var config = config()
        try config.setAppMode(bundleId: "com.example.Term", appName: "Term", mode: "raw")
        try config.setAppOutput(bundleId: "com.example.Term", appName: "Term", output: .copy, restoreClipboard: nil)
        try store.save(config)
        let object = try raw()
        // The mode is where every older build reads it, with no new fields
        // inside the entry for an older build to drop.
        let modes = try XCTUnwrap(object["app_modes"] as? [[String: Any]])
        XCTAssertEqual(Set(modes[0].keys), ["bundle_id", "app_name", "mode"])
        XCTAssertNotNil(object["app_profiles"])
    }

    func testRoundTrip() throws {
        var config = config()
        try config.setAppOutput(bundleId: "com.example.A", appName: "A", output: .copy, restoreClipboard: false)
        try store.save(config)
        let loaded = try store.load()
        XCTAssertEqual(loaded.appOutputRules, config.appOutputRules)
    }

    // MARK: Pure carry-over

    func testCarryOverWithoutAnOldValueIsTheNewValue() {
        let new: [Any] = [["bundle_id": "x"]]
        XCTAssertEqual((AppOutputRule.carryOver(old: nil, new: new) as? [[String: String]])?.first?["bundle_id"], "x")
        XCTAssertNil(AppOutputRule.carryOver(old: [] as [Any], new: nil))
    }

    func testCLINames() {
        XCTAssertEqual(AppOutput(cliName: "copy"), .copy)
        XCTAssertEqual(AppOutput(cliName: "neither"), .neither)
        XCTAssertEqual(AppOutput(cliName: "paste"), .paste)
        XCTAssertNil(AppOutput(cliName: "json"))
        XCTAssertNil(AppOutput(destination: .stdout))
    }

    // MARK: HUD

    private func outcome(_ delivery: Delivery) -> HUDOutcome? {
        if case .succeeded(let outcome) = HUDStateMachine.phase(for: delivery) { return outcome }
        return nil
    }

    func testHUDNamesTheAppWhoseRuleChangedTheOutput() {
        let copied = outcome(Delivery(destination: .clipboard, transcriptIsEmpty: false, mode: "raw", usedLLM: false, appRule: "Brave Browser"))
        XCTAssertEqual(copied?.title, "Copied")
        XCTAssertEqual(copied?.detail, "Set for Brave Browser")
        let plain = outcome(Delivery(destination: .autoPaste, transcriptIsEmpty: false, mode: "raw", usedLLM: false))
        XCTAssertEqual(plain?.title, "Pasted")
        XCTAssertNil(plain?.detail)
    }

    func testHUDSaysWhereATextKeptNowhereIs() {
        let kept = outcome(Delivery(destination: .none, transcriptIsEmpty: false, mode: "raw", usedLLM: false))
        XCTAssertEqual(kept?.title, "Kept in History")
        let nowhere = outcome(Delivery(destination: .none, transcriptIsEmpty: false, mode: "raw", usedLLM: false, appRule: "Safari", keptNowhere: true))
        XCTAssertEqual(nowhere?.style, .notice)
        XCTAssertEqual(nowhere?.title, "Not pasted or copied")
        XCTAssertEqual(nowhere?.detail, "Not kept: copy it from the menu bar")
    }

    /// #76's pinned sends report `destination: .none` with `sentTo` or
    /// `notSent`; those win over "Kept in History".
    func testPinnedSendTitlesWinOverKeptInHistory() {
        let sent = outcome(Delivery(destination: .none, transcriptIsEmpty: false, mode: "raw", usedLLM: false, sentTo: "vox · claude"))
        XCTAssertEqual(sent?.title, "Sent to vox · claude")
        let phase = HUDStateMachine.phase(for: Delivery(destination: .none, transcriptIsEmpty: false, mode: "raw", usedLLM: false, notSent: "vox · claude has closed"))
        guard case .failed(let held) = phase else { return XCTFail("expected Not sent, got \(phase)") }
        XCTAssertEqual(held.title, "Not sent")
    }
}
