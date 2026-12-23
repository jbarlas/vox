import XCTest

@testable import VoxKit

/// One app per dictation: the app whose mode applies also gets its privacy
/// rules (history, recordings, stats). Synthetic data; files live in a
/// throwaway directory.
final class DictationTargetTests: XCTestCase {
    private let slack = AppRef(bundleID: "com.example.Chat", name: "Chat")
    private let mail = AppRef(bundleID: "com.example.Mail", name: "Mail")

    /// Chat has an app mode and is set to "Exclude from Insights" and
    /// "Don't keep in session history"; recordings are on.
    private func excludedChatConfig() throws -> VoxConfig {
        var config = VoxConfig()
        try config.setAppMode(bundleId: slack.bundleID!, appName: slack.name, mode: "raw")
        config.insights = InsightsConfig(excludedApps: [
            AppExclusion(bundleID: slack.bundleID!, name: slack.name, excludeFromInsights: true, skipSessionHistory: true),
        ])
        config.output.keepRecordings = .forever
        return config
    }

    func testHotkeyUsesTheFrontmostAppOnly() {
        XCTAssertEqual(DictationTarget.resolve(source: .hotkey, frontmost: mail, lastExternal: slack), mail)
        // Vox's own window in front: the text goes into Vox.
        XCTAssertNil(DictationTarget.resolve(source: .hotkey, frontmost: nil, lastExternal: slack))
    }

    func testMenuBarStartUsesTheLastAppBeforeVox() {
        XCTAssertEqual(DictationTarget.resolve(source: .popover, frontmost: nil, lastExternal: slack), slack)
        XCTAssertEqual(DictationTarget.resolve(source: .popover, frontmost: mail, lastExternal: slack), mail)
        XCTAssertNil(DictationTarget.resolve(source: .popover, frontmost: nil, lastExternal: nil))
    }

    /// The review's repro: a menu-bar start into an excluded app got the
    /// app's mode but kept history, audio and a stats row.
    func testMenuBarStartIntoAnExcludedAppKeepsNoHistoryAudioOrStats() throws {
        let config = try excludedChatConfig()
        let target = DictationTarget.resolve(source: .popover, frontmost: nil, lastExternal: slack)

        let resolution = ModeResolution.resolve(config: config, picked: nil, appBundleId: target?.bundleID)
        guard case .appRule = resolution.reason else { return XCTFail("expected the app rule, got \(resolution)") }

        XCTAssertFalse(config.insightsSettings.keepsSessionHistory(for: target?.bundleID))
        XCTAssertFalse(config.keepsRecording(for: target?.bundleID))
        XCTAssertFalse(config.insightsSettings.recordsStats(for: target?.bundleID))

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("vox-target-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = InsightsStore(paths: VoxPaths(supportDirectory: home))
        let recorder = InsightsRecorder(store: store, config: config)
        XCTAssertFalse(recorder.keepsSessionHistory(app: target))
        let now = Date()
        let result = RecordResult(
            transcript: "Synthetic text.", rawTranscript: "synthetic text", mode: "raw", modeKind: .raw,
            model: "base.en", language: "en", durationMs: 2000, audioDurationMs: 2000, stopReason: .manual,
            startedAt: now, finishedAt: now.addingTimeInterval(2), timings: RecordTimings()
        )
        XCTAssertNil(recorder.record(result: result, id: UUID(), app: target, source: .popover))
        XCTAssertTrue(store.rows().isEmpty)

        // Without a target (the old behaviour) everything was kept.
        XCTAssertTrue(config.keepsRecording(for: nil))
        XCTAssertTrue(config.insightsSettings.keepsSessionHistory(for: nil))
    }

    // MARK: keep_recordings written by hand

    /// A default config.json with `output.keep_recordings` set to `value`
    /// (a JSON literal), as a hand edit would leave it.
    private func output(_ value: String) throws -> RecordingRetention? {
        let defaults = try VoxJSON.encoder().encode(VoxConfig())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: defaults) as? [String: Any])
        var output = try XCTUnwrap(object["output"] as? [String: Any])
        output["keep_recordings"] = try JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
        object["output"] = output
        let edited = try JSONSerialization.data(withJSONObject: object)
        return try VoxJSON.decoder().decode(VoxConfig.self, from: edited).output.keepRecordings
    }

    func testABoolOrNumberKeepRecordingsReadsLikeTheCLIAndDoesNotFailTheFile() throws {
        XCTAssertEqual(try output("true"), .forever)
        XCTAssertEqual(try output("false"), .off)
        XCTAssertEqual(try output("7"), .sevenDays)
        XCTAssertEqual(try output("30"), .thirtyDays)
        XCTAssertEqual(try output("0"), .off)
        let unknown = try output("90")
        XCTAssertEqual(unknown?.rawValue, "90")
        XCTAssertEqual(unknown?.isOn, false)
        XCTAssertEqual(try output(#""30d""#), .thirtyDays)
        XCTAssertEqual(try output(#""90d""#)?.rawValue, "90d")
    }

    func testKeepRecordingsIsStillWrittenAsAString() throws {
        var config = VoxConfig()
        config.output.keepRecordings = .forever
        let json = String(decoding: try VoxJSON.encoder().encode(config), as: UTF8.self)
        XCTAssertTrue(json.contains(#""keep_recordings":"forever""#) || json.contains(#""keep_recordings" : "forever""#), json)
    }
}
