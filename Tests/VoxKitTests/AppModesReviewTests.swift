import XCTest

@testable import VoxKit

/// Review fixes for per-app modes: a bad rule never makes config.json
/// unreadable, an unreadable config.json is never written over, keys from a
/// newer build survive a save, and a menu-bar pick expires. Synthetic data;
/// files live in a throwaway directory.
final class AppModesReviewTests: XCTestCase {
    private var root: URL!
    private var store: ConfigStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-appmodes-review-\(UUID().uuidString)")
        let paths = VoxPaths(supportDirectory: root)
        try paths.createSupportDirectories()
        store = ConfigStore(paths: paths)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func decode(_ json: String) throws -> VoxConfig {
        try VoxJSON.decoder().decode(VoxConfig.self, from: Data(json.utf8))
    }

    // MARK: Lenient app_modes

    func testOneBadRuleIsDroppedAndTheRestOfTheConfigLoads() throws {
        let config = try decode("""
            {"model": "base.en", "app_modes": [
              {"bundle_id": "com.example.Terminal", "mode": "raw"},
              {"bundle_id": "com.example.Mail"},
              "not a rule",
              {"bundle_id": "  ", "mode": "raw"},
              {"bundle_id": "COM.EXAMPLE.TERMINAL", "mode": "smooth"},
              {"bundle_id": "com.example.Notes", "mode": "smooth", "from_a_newer_vox": 1}
            ]}
            """)
        XCTAssertEqual(config.model, "base.en", "the rest of the config is kept")
        XCTAssertEqual(config.appModeRules.map(\.bundleId), ["com.example.Terminal", "com.example.Notes"])
        XCTAssertEqual(config.appModeRule(for: "com.example.terminal")?.mode, "raw", "the first of two case-only duplicates wins")
        XCTAssertEqual(Set(config.appModeRules.map(\.id)).count, config.appModeRules.count, "ids are unique for ForEach")
        XCTAssertNoThrow(try config.validate())
    }

    func testAppModesOfTheWrongShapeAreIgnored() throws {
        for value in [#"{"com.example.Terminal": "raw"}"#, #""raw""#, "42", "null", "[]"] {
            let config = try decode(#"{"model": "base.en", "app_modes": \#(value)}"#)
            XCTAssertNil(config.appModes, value)
            XCTAssertEqual(config.model, "base.en", value)
        }
    }

    func testDropsAreReported() {
        struct Probe: Decodable {
            var rules: [AppModeRule]?
            var drops: [AppModeRule.Unreadable] = []
            enum CodingKeys: String, CodingKey { case appModes = "app_modes" }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                var drops: [AppModeRule.Unreadable] = []
                rules = AppModeRule.decodeLeniently(from: container, forKey: .appModes) { drops.append($0) }
                self.drops = drops
            }
        }
        let probe = try? JSONDecoder().decode(Probe.self, from: Data(#"{"app_modes": [{"mode": "raw"}, {"bundleId": "a.b", "mode": "raw"}]}"#.utf8))
        XCTAssertEqual(probe?.drops, [AppModeRule.Unreadable(index: 0, message: "entry 1 is not a valid rule")])
        XCTAssertEqual(probe?.rules?.map(\.bundleId), ["a.b"])
    }

    // MARK: Never writing over an unreadable config

    func testUnreadableConfigIsNeverWrittenOver() throws {
        let bad = Data(#"{"model": "base.en", "hotkey": "#.utf8)
        try bad.write(to: store.paths.configFile)
        var mutated = false
        XCTAssertThrowsError(try store.updateIfReadable { _ in mutated = true }) { error in
            XCTAssertTrue(error is UnreadableConfigError, "\(error)")
            XCTAssertTrue((error as? UnreadableConfigError)?.description.contains("isn't saving changes") == true)
        }
        XCTAssertFalse(mutated)
        XCTAssertEqual(try Data(contentsOf: store.paths.configFile), bad, "the file is untouched")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(siblings.contains { $0.hasPrefix("config.invalid") }, "nothing quarantined behind the user's back")
    }

    func testAConfigThatFailsValidationIsNotWrittenOverEither() throws {
        let invalid = Data(#"{"default_mode": "no-such-mode"}"#.utf8)
        try invalid.write(to: store.paths.configFile)
        XCTAssertThrowsError(try store.updateIfReadable { $0.model = "base.en" })
        XCTAssertEqual(try Data(contentsOf: store.paths.configFile), invalid)
    }

    func testUpdateIfReadableCreatesAMissingFileAndRethrowsEditErrors() throws {
        let saved = try store.updateIfReadable { $0.model = "base.en" }
        XCTAssertEqual(saved.model, "base.en")
        XCTAssertEqual(try store.load().model, "base.en")
        XCTAssertThrowsError(try store.updateIfReadable { try $0.setAppMode(bundleId: "com.example.A", appName: nil, mode: "nope") }) { error in
            XCTAssertFalse(error is UnreadableConfigError, "a rejected edit is not an unreadable file")
        }
    }

    // MARK: Keys from a newer build

    func testSaveKeepsTopLevelKeysThisBuildDoesNotKnow() throws {
        try Data(#"{"model": "base.en", "from_a_newer_vox": {"x": [1, 2]}, "app_modes": [{"bundle_id": "com.example.A", "mode": "raw"}]}"#.utf8)
            .write(to: store.paths.configFile)
        _ = try store.update { $0.language = "fr" }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.configFile)) as? [String: Any]
        XCTAssertEqual((object?["from_a_newer_vox"] as? [String: Any])?["x"] as? [Int], [1, 2])
        XCTAssertEqual(object?["language"] as? String, "fr")

        // A key this build knows is written as this build has it, even when
        // that means leaving it out: removing the last rule removes app_modes.
        _ = try store.update { $0.removeAppMode(bundleId: "com.example.A") }
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.configFile)) as? [String: Any]
        XCTAssertNil(after?["app_modes"])
        XCTAssertNotNil(after?["from_a_newer_vox"])
    }

    func testSaveWithNothingUnknownWritesExactlyWhatTheEncoderWrites() throws {
        var config = VoxConfig()
        try config.setAppMode(bundleId: "com.example.A", appName: "A", mode: "raw")
        try store.save(config)
        try store.save(config)
        XCTAssertEqual(try Data(contentsOf: store.paths.configFile), try VoxJSON.encoder(pretty: true).encode(config))
    }

    func testKnownKeysCoverEverythingTheEncoderWrites() throws {
        var config = VoxConfig()
        config.insights = .default
        config.sendSeededVocabToRemoteLlm = true
        try config.setAppMode(bundleId: "com.example.A", appName: nil, mode: "raw")
        let object = try JSONSerialization.jsonObject(with: VoxJSON.encoder().encode(config)) as? [String: Any]
        let written = Set(object?.keys.map { $0 } ?? [])
        XCTAssertTrue(written.isSubset(of: VoxConfig.knownJSONKeys), "\(written.subtracting(VoxConfig.knownJSONKeys))")
        XCTAssertTrue(VoxConfig.knownJSONKeys.isSuperset(of: ["app_modes", "send_seeded_vocab_to_remote_llm", "default_mode"]))
    }

    // MARK: The menu-bar pick

    func testPickAppliesOnlyToItsAppAndOnlyForAWhile() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let pick = ModePick(mode: "email", appBundleId: "com.example.Mail", madeAt: start)
        XCTAssertEqual(pick.mode(forApp: "COM.EXAMPLE.MAIL", at: start.addingTimeInterval(60)), "email")
        XCTAssertNil(pick.mode(forApp: "com.example.Terminal", at: start.addingTimeInterval(60)), "another app")
        XCTAssertNil(pick.mode(forApp: nil, at: start.addingTimeInterval(60)), "Vox itself in front")
        XCTAssertNil(pick.mode(forApp: "com.example.Mail", at: start.addingTimeInterval(ModePick.lifetime)), "expired")
        XCTAssertNil(pick.mode(forApp: "com.example.Mail", at: start.addingTimeInterval(-1)), "clock went back")

        let anywhere = ModePick(mode: "raw", appBundleId: nil, madeAt: start)
        XCTAssertEqual(anywhere.mode(forApp: "com.example.Terminal", at: start), "raw")
        XCTAssertNil(anywhere.mode(forApp: "com.example.Terminal", at: start.addingTimeInterval(8 * 3600)))
    }

    // MARK: Small consistency fixes

    func testVoxItselfCannotHaveARule() {
        var config = VoxConfig()
        XCTAssertThrowsError(try config.setAppMode(bundleId: "AI.VOX.VOX", appName: "Vox", mode: "raw"))
        XCTAssertNil(config.appModes)
    }

    func testResettingKeepsTheStoredBundleIdAndRemoveTrims() throws {
        var config = VoxConfig()
        try config.setAppMode(bundleId: "com.example.Mail", appName: "Mail", mode: "raw")
        try config.setAppMode(bundleId: "COM.EXAMPLE.MAIL", appName: nil, mode: "smooth")
        XCTAssertEqual(config.appModeRules, [AppModeRule(bundleId: "com.example.Mail", appName: "Mail", mode: "smooth")])
        XCTAssertTrue(config.removeAppMode(bundleId: "  com.example.Mail "))
        XCTAssertNil(config.appModes)
    }

    // MARK: Round 3: skipped entries are kept; privacy while unreadable

    private func rawFile() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.configFile)) as? [String: Any] ?? [:]
    }

    func testSkippedRulesAreWrittenBackUnchangedOnAnUnrelatedSave() throws {
        try Data(#"""
            {"notes_url": "http://127.0.0.1:4000/v1", "app_modes": [
              {"bundle_id": "com.example.T"},
              {"bundle_id": "com.example.U", "mode": "raw"},
              {"bundle_id": "COM.EXAMPLE.U", "mode": "smooth"},
              {"bundle_id": "com.example.S", "mode": "cleanup", "app_name": 5}
            ]}
            """#.utf8).write(to: store.paths.configFile)
        XCTAssertEqual(store.unreadableAppModeEntries().compactMap(\.index), [0, 2, 3])

        _ = try store.update { $0.vocabulary = ["Zephyrine"] }
        let rules = try rawFile()["app_modes"] as? [[String: Any]]
        XCTAssertEqual(rules?.count, 4, "nothing the user wrote is lost")
        XCTAssertEqual(rules?.first?["bundle_id"] as? String, "com.example.U", "rules Vox reads come first")
        XCTAssertEqual(rules?.compactMap { $0["mode"] as? String }, ["raw", "smooth", "cleanup"])
        XCTAssertEqual(rules?[1]["bundle_id"] as? String, "com.example.T")
        XCTAssertEqual(rules?[3]["app_name"] as? Int, 5, "kept exactly as written")
        XCTAssertEqual(try store.load().appModeRules.map(\.bundleId), ["com.example.U"])

        // Stable: a second save doesn't duplicate them; editing rules keeps them.
        _ = try store.update { try $0.setAppMode(bundleId: "com.example.V", appName: nil, mode: "raw") }
        _ = try store.update { $0.language = "en" }
        XCTAssertEqual((try rawFile()["app_modes"] as? [Any])?.count, 5)
        XCTAssertEqual(store.unreadableAppModeEntries().count, 3)

        // Slashes stay readable both when the file is re-serialised and in
        // the encoder's own output (llm.base_url).
        let text = String(decoding: try Data(contentsOf: store.paths.configFile), as: UTF8.self)
        XCTAssertTrue(text.contains("\"notes_url\" : \"http://127.0.0.1:4000/v1\""), text)
        XCTAssertTrue(text.contains("\"base_url\" : \"http://"), text)
        XCTAssertFalse(text.contains("\\/"))
    }

    func testANonListAppModesValueIsKept() throws {
        try Data(#"{"app_modes": {"com.example.T": "raw"}}"#.utf8).write(to: store.paths.configFile)
        _ = try store.update { $0.language = "fr" }
        XCTAssertEqual((try rawFile()["app_modes"] as? [String: String])?["com.example.T"], "raw", "no rules to write: kept in place")

        _ = try store.update { try $0.setAppMode(bundleId: "com.example.U", appName: nil, mode: "raw") }
        let object = try rawFile()
        XCTAssertEqual((object["app_modes"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(((object["app_modes_unreadable"] as? [Any])?.first as? [String: String])?["com.example.T"], "raw", "moved aside, not deleted")
        _ = try store.update { $0.language = "de" }
        XCTAssertNotNil(try rawFile()["app_modes_unreadable"], "and kept from then on")
    }

    func testUnreadableFallbackKeepsAndAnalysesNothing() {
        let config = VoxConfig.unreadableFallback
        XCTAssertFalse(config.output.keepSessionHistory)
        XCTAssertFalse(config.insightsSettings.isEnabled)
        XCTAssertFalse(config.insightsSettings.analysisEnabled)
        XCTAssertNil(config.appModes)
        XCTAssertNoThrow(try config.validate())
    }

    // MARK: Round 4

    func testRemovingARuleAlsoRemovesItsCaseOnlyDuplicate() throws {
        try Data(#"{"app_modes": [{"bundle_id": "com.apple.mail", "mode": "raw"}, {"bundle_id": "com.apple.Mail", "mode": "cleanup"}, {"bundle_id": "com.example.T"}]}"#.utf8)
            .write(to: store.paths.configFile)

        // While the app has a rule, the superseded duplicate is kept.
        _ = try store.update { try $0.setAppMode(bundleId: "com.apple.mail", appName: nil, mode: "smooth") }
        XCTAssertEqual((try rawFile()["app_modes"] as? [Any])?.count, 3)
        XCTAssertEqual(try store.load().appModeRule(for: "com.apple.mail")?.mode, "smooth")

        // Removing it removes the duplicate too, so the removal sticks; the
        // broken entry for another app is still kept.
        _ = try store.update { XCTAssertTrue($0.removeAppMode(bundleId: "com.apple.mail")) }
        XCTAssertNil(try store.load().appModeRule(for: "com.apple.mail"), "the duplicate didn't take over")
        let left = try rawFile()["app_modes"] as? [[String: Any]]
        XCTAssertEqual(left?.count, 1)
        XCTAssertEqual(left?.first?["bundle_id"] as? String, "com.example.T")
    }

    func testDeletingAModeAlsoDropsADuplicateOfItsRule() throws {
        var config = VoxConfig()
        config.modes.append(ModeDefinition(name: "Memo", kind: .llm, prompt: "Write a memo."))
        try store.save(config)
        var object = try rawFile()
        object["app_modes"] = [["bundle_id": "com.u", "mode": "Memo"], ["bundle_id": "COM.U", "mode": "raw"]]
        try JSONSerialization.data(withJSONObject: object).write(to: store.paths.configFile)

        _ = try store.update { try $0.removeMode(named: "Memo") }
        XCTAssertNil(try rawFile()["app_modes"], "the app goes back to the default mode")
        XCTAssertNil(try store.load().appModeRule(for: "com.u"))
    }

    func testASecondNonListValueIsAddedToTheAsideList() throws {
        try Data(#"{"app_modes": {"com.t": "raw"}}"#.utf8).write(to: store.paths.configFile)
        _ = try store.update { try $0.setAppMode(bundleId: "com.u", appName: nil, mode: "raw") }
        var object = try rawFile()
        object["app_modes"] = "garbage2"
        try JSONSerialization.data(withJSONObject: object).write(to: store.paths.configFile)

        _ = try store.update { try $0.setAppMode(bundleId: "com.v", appName: nil, mode: "raw") }
        let aside = try rawFile()["app_modes_unreadable"] as? [Any]
        XCTAssertEqual(aside?.count, 2)
        XCTAssertEqual(aside?.last as? String, "garbage2")
        XCTAssertEqual(try store.load().appModeRules.map(\.bundleId), ["com.v"])
        XCTAssertEqual(store.unreadableAppModeEntries().map(\.message), ["app_modes_unreadable holds 2 values moved out of app_modes"],
                       "the pane points at it")
    }

    func testAHistoryWithARaisedLimitDoesNotTrim() throws {
        let paths = store.paths
        let small = SessionHistory(paths: paths, limit: nil)
        for index in 0..<120 {
            try small.append(SessionEntry(transcript: "synthetic \(index)", mode: "raw", model: "tiny.en"))
        }
        XCTAssertNil(SessionHistory(paths: paths, limit: nil).limit)
        XCTAssertEqual(SessionHistory(paths: paths, limit: 0).limit, 1, "clamped")
        try SessionHistory(paths: paths, limit: nil).append(SessionEntry(transcript: "synthetic new", mode: "raw", model: "tiny.en"))
        XCTAssertEqual(try SessionHistory(paths: paths).entries().count, 121)
    }
}
