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
            var drops: [String] = []
            enum CodingKeys: String, CodingKey { case appModes = "app_modes" }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                var drops: [String] = []
                rules = AppModeRule.decodeLeniently(from: container, forKey: .appModes) { drops.append($0) }
                self.drops = drops
            }
        }
        let probe = try? JSONDecoder().decode(Probe.self, from: Data(#"{"app_modes": [{"mode": "raw"}, {"bundleId": "a.b", "mode": "raw"}]}"#.utf8))
        XCTAssertEqual(probe?.drops.count, 1)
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
}
