import Foundation
import XCTest

@testable import VoxKit

/// Keep recordings: retention, delete cascade, per-app exclusion and the
/// two-model eval, all against synthetic audio in a throwaway VOX_HOME.
final class RecordingsTests: XCTestCase {
    private var home: URL!
    private var paths: VoxPaths!
    private var store: RecordingStore!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vox-recordings-\(UUID().uuidString)")
        paths = VoxPaths(supportDirectory: home)
        try paths.createSupportDirectories()
        store = RecordingStore(paths: paths)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: Synthetic audio

    /// A 16 kHz mono 16-bit WAV of a sine tone: stands in for a dictation.
    static func syntheticWAV(seconds: Double = 0.5, frequency: Double = 440) -> Data {
        let rate = 16_000
        let count = Int(Double(rate) * seconds)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + count * 2))
        data.append(contentsOf: Array("WAVE".utf8)); data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(rate)); append(UInt32(rate * 2))
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(count * 2))
        for index in 0..<count {
            let sample = sin(2 * Double.pi * frequency * Double(index) / Double(rate)) * 0.3
            append(Int16(sample * Double(Int16.max)))
        }
        return data
    }

    /// Writes a synthetic recording for `id`, last modified `age` ago.
    @discardableResult
    private func addRecording(_ id: UUID, age: TimeInterval = 0, now: Date = Date()) throws -> URL {
        let source = home.appendingPathComponent("source-\(id.uuidString).wav")
        try Self.syntheticWAV().write(to: source)
        try store.importFile(at: source, id: id)
        try? FileManager.default.removeItem(at: source)
        let url = store.url(for: id)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    private func entry(_ id: UUID = UUID(), text: String = "synthetic dictation", model: String = "small.en") -> SessionEntry {
        SessionEntry(id: id, transcript: text, rawTranscript: text, mode: "raw", model: model, audioDurationMs: 500)
    }

    // MARK: Retention

    func testSweepDropsRecordingsOlderThanTheRetentionPeriod() throws {
        let now = Date()
        let fresh = UUID(), week = UUID(), month = UUID()
        for id in [fresh, week, month] { try addRecording(id, now: now) }

        // Expiry goes by when the session was recorded, not the file's date
        // (all three files were written just now).
        let sessions = [fresh: now.addingTimeInterval(-3600), week: now.addingTimeInterval(-8 * 86_400), month: now.addingTimeInterval(-31 * 86_400)]
        var result = store.sweep(retention: .thirtyDays, sessions: sessions, now: now)
        XCTAssertEqual(result.expired, 1)
        XCTAssertEqual(store.ids(), [fresh, week])

        result = store.sweep(retention: .sevenDays, sessions: sessions, now: now)
        XCTAssertEqual(result.expired, 1)
        XCTAssertEqual(store.ids(), [fresh])
    }

    func testForeverKeepsOldRecordingsAndOffDeletesThemAll() throws {
        let now = Date()
        let old = UUID(), fresh = UUID()
        try addRecording(old, now: now)
        try addRecording(fresh, now: now)
        let sessions = [old: now.addingTimeInterval(-400 * 86_400), fresh: now]
        XCTAssertEqual(store.sweep(retention: .forever, sessions: sessions, now: now).total, 0)
        XCTAssertEqual(store.ids(), [old, fresh])

        XCTAssertEqual(store.sweep(retention: .off, sessions: sessions, now: now).expired, 2)
        XCTAssertTrue(store.ids().isEmpty)
    }

    func testFileDateIsOnlyAFallbackWhenTheSessionDateIsUnknown() throws {
        let now = Date()
        let old = UUID()
        try addRecording(old, age: 40 * 86_400, now: now)
        // History unreadable: no session dates, so the file's date decides.
        XCTAssertEqual(store.sweep(retention: .thirtyDays, sessions: nil, now: now).expired, 1)
    }

    func testAnUnknownRetentionValueKeepsEverythingAndRecordsNothing() throws {
        let now = Date()
        let old = UUID(), orphan = UUID()
        try addRecording(old, now: now)
        try addRecording(orphan, now: now)
        let newer = RecordingRetention(rawValue: "90d")
        XCTAssertFalse(newer.isKnown)
        XCTAssertFalse(newer.isOn, "this build can't honour it, so it doesn't record")
        let result = store.sweep(retention: newer, sessions: [old: now.addingTimeInterval(-400 * 86_400)], now: now)
        XCTAssertEqual(result.total, 0, "a setting this build doesn't understand deletes nothing")
        XCTAssertEqual(store.ids(), [old, orphan])
    }

    // MARK: Fail safe (review round 2)

    /// HIGH 1: an older `vox` rewriting config.json drops the key it doesn't
    /// know; that must not read as "off" and wipe recordings kept Forever.
    func testAConfigWithoutTheKeyDeletesNothing() throws {
        try editConfig { $0["keep_recordings"] = "forever" }
        let item = entry()
        try SessionHistory(paths: paths, limit: nil).append(item)
        try addRecording(item.id)
        let orphan = UUID()
        try addRecording(orphan)
        // What a pre-recordings `vox config set …` writes back.
        try editConfig { $0["keep_recordings"] = nil }

        let swept = try XCTUnwrap(store.sweepPerConfig())
        XCTAssertNil(swept.config.output.keepRecordings)
        XCTAssertEqual(swept.result.total, 0)
        XCTAssertEqual(store.ids(), [item.id, orphan])
        XCTAssertEqual(store.sweep(retention: nil, sessions: [:]).total, 0)
        XCTAssertEqual(store.ids().count, 2)
        // …and records nothing new until it is set again.
        XCTAssertFalse(swept.config.keepsRecording(for: nil))
        let (id, partial) = try prepareSave()
        try editConfig { $0["keep_recordings"] = nil }
        XCTAssertFalse(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: store.generation()))
    }

    /// Round 3 (adversarial M-A): a missing key with recordings kept shows
    /// as its own state, never as "Off" (which deletes everywhere else).
    func testAMissingKeyIsShownAsNotSetNotOff() throws {
        var config = VoxConfig()
        XCTAssertNil(config.output.keepRecordings)
        XCTAssertEqual(try ConfigKeys.get("output.keep_recordings", from: config), "unset")
        XCTAssertEqual(RecordingRetention.display(setting: nil, hasRecordings: true), .notSet)
        XCTAssertEqual(RecordingRetention.display(setting: nil, hasRecordings: true).label, "Not set")
        XCTAssertEqual(RecordingRetention.display(setting: nil, hasRecordings: false), .off, "a fresh install: nothing kept")
        XCTAssertEqual(RecordingRetention.display(setting: .sevenDays, hasRecordings: true), .sevenDays)
        XCTAssertFalse(RecordingRetention.notSet.isOn)
        XCTAssertNil(RecordingRetention(argument: "not set"), "never written from the CLI")
        try ConfigKeys.set("output.keep_recordings", to: "30d", in: &config)
        try ConfigKeys.set("output.keep_recordings", to: "unset", in: &config)
        XCTAssertNil(config.output.keepRecordings, "get's output feeds back into set")
        // Picking Off from there is a real change: it is written and deletes.
        try ConfigKeys.set("output.keep_recordings", to: "off", in: &config)
        XCTAssertEqual(try ConfigKeys.get("output.keep_recordings", from: config), "off")
        try addRecording(UUID())
        XCTAssertEqual(store.sweep(retention: config.output.keepRecordings, sessions: [:]).expired, 1)
    }

    /// Only an explicit "off" deletes, and `config set … off` writes it out.
    func testOffIsWrittenExplicitly() throws {
        var config = VoxConfig()
        try ConfigKeys.set("output.keep_recordings", to: "off", in: &config)
        XCTAssertEqual(config.output.keepRecordings, .off)
        let json = String(decoding: try VoxJSON.encoder().encode(config.output), as: UTF8.self)
        XCTAssertTrue(json.contains(#""keep_recordings":"off""#), json)
    }

    /// HIGH 2: a config.json this build can't decode (a newer Vox's value,
    /// a typo) must not fall back to a default config and sweep by it.
    func testAnUnreadableConfigDeletesNothingAndKeepsNothing() throws {
        let ids = [UUID(), UUID(), UUID()]
        for id in ids { try addRecording(id) }
        let (id, partial) = try prepareSave()
        try editConfig {
            $0["keep_recordings"] = "off"
            $0["destination"] = "future-destination"
        }
        XCTAssertThrowsError(try ConfigStore(paths: paths).load())

        XCTAssertNil(store.sweepPerConfig())
        XCTAssertEqual(store.ids(), Set(ids))
        XCTAssertFalse(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: store.generation()))

        // No config at all reads as the defaults, which never set the key:
        // nothing deleted either.
        try FileManager.default.removeItem(at: paths.configFile)
        XCTAssertEqual(try XCTUnwrap(store.sweepPerConfig()).result.total, 0)
        XCTAssertEqual(store.ids(), Set(ids))
    }

    /// MEDIUM 3: a corrupt sessions.json is set aside, not overwritten by the
    /// next dictation, and its recordings stay while the backup does.
    /// Round 3: recording carries on normally against the new history.
    func testACorruptHistoryIsSetAsideAndRecordingCarriesOn() throws {
        try editConfig { $0["keep_recordings"] = "forever" }
        let history = SessionHistory(paths: paths, limit: nil)
        let before = [entry(), entry(), entry()]
        for item in before {
            try history.append(item)
            try addRecording(item.id)
        }
        XCTAssertNil(history.lastSetAside)
        try Data("not json".utf8).write(to: paths.sessionsFile)

        // The next dictation starts a fresh history and says so, once.
        let next = entry(text: "after the corruption")
        try history.append(next)
        let backup = try XCTUnwrap(history.lastSetAside)
        XCTAssertEqual(history.corruptBackups(), [backup])
        XCTAssertEqual(try Data(contentsOf: backup), Data("not json".utf8), "the old history can still be recovered")
        XCTAssertEqual(try permissions(backup), 0o600)
        XCTAssertEqual(try history.entries().map(\.id), [next.id])

        // Its recording (and every later one) commits as usual.
        try store.createDirectory()
        var partial = store.partialURL(for: next.id)
        try Self.syntheticWAV().write(to: partial)
        XCTAssertTrue(try store.commit(partialAt: partial, id: next.id, bundleID: nil, generation: store.generation()))
        let later = entry()
        try history.append(later)
        XCTAssertNil(history.lastSetAside, "set aside once, not on every append")
        partial = store.partialURL(for: later.id)
        try Self.syntheticWAV().write(to: partial)
        XCTAssertTrue(try store.commit(partialAt: partial, id: later.id, bundleID: nil, generation: store.generation()))

        // Recordings from before aren't orphans while the backup is there,
        // through `vox record`'s own sweep and every later one.
        XCTAssertNil(history.orphanReferenceIfSafe())
        XCTAssertEqual(try XCTUnwrap(store.sweepPerConfig()).result.total, 0)
        XCTAssertEqual(store.ids(), Set(before.map(\.id) + [next.id, later.id]))

        // Deleting the backup (Privacy & data, or "Delete all Insights
        // data") lets them go as orphans; the new ones stay.
        XCTAssertEqual(history.deleteCorruptBackups(), 1)
        XCTAssertEqual(try XCTUnwrap(store.sweepPerConfig()).result.orphaned, 3)
        XCTAssertEqual(store.ids(), [next.id, later.id])
    }

    func testClearingHistoryRemovesASetAsideBackup() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(entry())
        try Data("not json".utf8).write(to: paths.sessionsFile)
        try history.append(entry())
        XCTAssertEqual(history.corruptBackups().count, 1)
        try history.clear()
        XCTAssertTrue(history.corruptBackups().isEmpty)
        XCTAssertEqual(history.orphanReferenceIfSafe(), [:])
    }

    /// LOW 5: off removes partial writes at once, however new.
    func testOffRemovesPartialWritesAtOnce() throws {
        let kept = UUID()
        try addRecording(kept)
        let writing = store.partialURL(for: UUID())
        try Self.syntheticWAV().write(to: writing)
        let result = store.sweep(retention: .off, sessions: [:])
        XCTAssertEqual(result.expired, 1)
        XCTAssertEqual(result.partials, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: writing.path))
    }

    /// LOW 7: kept audio stays out of Time Machine.
    func testTheRecordingsFolderIsExcludedFromBackups() throws {
        try addRecording(UUID())
        XCTAssertTrue(store.isExcludedFromBackup())
    }

    /// LOW 11: a symlink in place of recordings/ is never followed.
    func testASymlinkedRecordingsFolderIsRefused() throws {
        let elsewhere = home.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        try FileManager.default.createSymbolicLink(at: store.directory, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try store.createDirectory())
        store.sweep(retention: .forever, sessions: [:])
        XCTAssertEqual(try permissions(elsewhere), 0o755, "the link's target is left alone")
    }

    /// LOW 10: committing never waits on the session history lock, so a
    /// dictation's `history.append` doesn't queue behind an encode.
    func testCommitDoesNotTakeTheHistoryLock() throws {
        let (id, partial) = try prepareSave()
        let kept = try FileLock.withLock(at: paths.sessionsLockFile) {
            try store.commit(partialAt: partial, id: id, bundleID: nil, generation: store.generation())
        }
        XCTAssertTrue(kept)
    }

    /// Edits `output` in config.json as raw JSON, the way another writer
    /// (an older `vox`, a hand edit) would.
    private func editConfig(_ edit: (inout [String: Any]) -> Void) throws {
        if !FileManager.default.fileExists(atPath: paths.configFile.path) {
            try ConfigStore(paths: paths).save(VoxConfig())
        }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.configFile)) as? [String: Any])
        var output = root["output"] as? [String: Any] ?? [:]
        edit(&output)
        root["output"] = output
        try JSONSerialization.data(withJSONObject: root).write(to: paths.configFile)
    }

    func testSweepDeletesOrphansButNotWhenHistoryIsUnreadable() throws {
        let kept = UUID(), orphan = UUID()
        try addRecording(kept)
        try addRecording(orphan)
        try SessionHistory(paths: paths, limit: nil).append(entry(kept))

        // A corrupt history must not count every recording as an orphan.
        let saved = try Data(contentsOf: paths.sessionsFile)
        try Data("not json".utf8).write(to: paths.sessionsFile)
        XCTAssertNil(SessionHistory(paths: paths, limit: nil).idsIfReadable())
        XCTAssertEqual(store.sweep(retention: .forever).total, 0)
        XCTAssertEqual(store.ids(), [kept, orphan])

        try saved.write(to: paths.sessionsFile)
        let result = store.sweep(retention: .forever)
        XCTAssertEqual(result.orphaned, 1)
        XCTAssertEqual(store.ids(), [kept])
    }

    func testSweepClearsOnlyAbandonedPartialWrites() throws {
        try store.createDirectory()
        let now = Date()
        let stale = store.partialURL(for: UUID())
        let writing = store.partialURL(for: UUID())
        try Self.syntheticWAV().write(to: stale)
        try Self.syntheticWAV().write(to: writing)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 3600)], ofItemAtPath: stale.path)

        let result = store.sweep(retention: .forever, sessions: [:], now: now)
        XCTAssertEqual(result.partials, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: writing.path))
        // A partial is never listed as a recording.
        XCTAssertTrue(store.recordings().isEmpty)
    }

    func testUsageCountsFinishedRecordings() throws {
        try addRecording(UUID())
        try addRecording(UUID())
        let usage = store.usage()
        XCTAssertEqual(usage.count, 2)
        XCTAssertEqual(usage.bytes, Int64(Self.syntheticWAV().count * 2))
        XCTAssertEqual(store.deleteAll(), 2)
        XCTAssertEqual(store.usage(), RecordingStore.Usage())
    }

    // MARK: Delete cascade

    func testHistoryTrimDeletesTheTrimmedEntrysRecording() throws {
        let history = SessionHistory(paths: paths, limit: 2)
        let first = entry(), second = entry(), third = entry()
        for item in [first, second, third] {
            try history.append(item)
            try addRecording(item.id)
        }
        // `first` was trimmed when `third` arrived; its audio went with it.
        // (`third`'s recording was written after its entry, as in the app.)
        XCTAssertEqual(try history.entries().map(\.id), [third.id, second.id])
        XCTAssertFalse(store.hasRecording(first.id))
        XCTAssertTrue(store.hasRecording(second.id))
        XCTAssertTrue(store.hasRecording(third.id))
    }

    func testClearingHistoryDeletesEveryRecording() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        for _ in 0..<3 {
            let item = entry()
            try history.append(item)
            try addRecording(item.id)
        }
        try history.clear()
        XCTAssertTrue(try history.entries().isEmpty)
        XCTAssertTrue(store.ids().isEmpty)
    }

    func testUpdatingAnEntryKeepsItsIDAndRecording() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        let item = entry(text: "the original transcript")
        try history.append(item)
        try addRecording(item.id)
        XCTAssertTrue(try history.update(id: item.id) {
            $0.rawTranscript = "the re-transcribed text"
            $0.retranscribedWith = "base.en"
            $0.id = UUID()  // ignored: the id is the recording's key
        })
        let updated = try XCTUnwrap(history.entries().first)
        XCTAssertEqual(updated.rawTranscript, "the re-transcribed text")
        XCTAssertEqual(updated.transcript, "the original transcript", "what was pasted is never rewritten")
        XCTAssertEqual(InsightsSessionText(entry: updated)?.retranscribedWith, "base.en")
        XCTAssertEqual(InsightsSessionText(entry: updated)?.pasted, "the original transcript")
        XCTAssertEqual(try history.entries().first?.id, item.id)
        XCTAssertTrue(store.hasRecording(item.id))
        XCTAssertFalse(try history.update(id: UUID()) { _ in })
    }

    // MARK: Permissions

    func testRecordingsAreOwnerOnlyIncludingOnesWrittenBefore() throws {
        // As an older build left them: world-readable.
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        let legacy = store.url(for: UUID())
        try Self.syntheticWAV().write(to: legacy)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: legacy.path)

        store.sweep(retention: .forever, sessions: nil)
        XCTAssertEqual(try permissions(store.directory), 0o700)
        XCTAssertEqual(try permissions(legacy), 0o600)

        let fresh = try addRecording(UUID())
        XCTAssertEqual(try permissions(fresh), 0o600)
    }

    func testANewSaveIsOwnerOnly() throws {
        let (id, partial) = try prepareSave()
        XCTAssertTrue(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: store.generation()))
        XCTAssertEqual(try permissions(store.url(for: id)), 0o600)
        XCTAssertEqual(try permissions(store.directory), 0o700)
    }

    private func permissions(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).intValue & 0o777
    }

    // MARK: Late saves

    /// An entry in history, recordings on in config.json, and a finished
    /// partial waiting to be committed: an encode in flight.
    private func prepareSave(retention: RecordingRetention = .thirtyDays) throws -> (UUID, URL) {
        var config = VoxConfig()
        config.output.keepRecordings = retention
        try ConfigStore(paths: paths).save(config)
        let item = entry()
        try SessionHistory(paths: paths, limit: nil).append(item)
        try store.createDirectory()
        let partial = store.partialURL(for: item.id)
        try Self.syntheticWAV().write(to: partial)
        return (item.id, partial)
    }

    func testASaveIsDroppedWhenRecordingsWereTurnedOffMeanwhile() throws {
        let (id, partial) = try prepareSave()
        // `vox config set output.keep_recordings off` while it encoded.
        var config = try ConfigStore(paths: paths).load()
        config.output.keepRecordings = .off
        try ConfigStore(paths: paths).save(config)
        XCTAssertFalse(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: store.generation()))
        XCTAssertFalse(store.hasRecording(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    func testASaveIsDroppedWhenItsEntryWasClearedMeanwhile() throws {
        let (id, partial) = try prepareSave()
        let generation = store.generation()
        try SessionHistory(paths: paths, limit: nil).clear()
        XCTAssertFalse(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: generation))
        XCTAssertTrue(store.ids().isEmpty)
    }

    func testASaveRequestedBeforeDeleteAllIsDropped() throws {
        let (id, partial) = try prepareSave()
        let requested = store.generation()
        store.deleteAll()
        // The partial was removed by delete-all; an encoder finishing late
        // writes it again.
        try Self.syntheticWAV().write(to: partial)
        XCTAssertFalse(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: requested))
        XCTAssertFalse(store.hasRecording(id))
        // A later dictation is kept as usual.
        try Self.syntheticWAV().write(to: partial)
        XCTAssertTrue(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: store.generation()))
    }

    /// LOW 6: delete-all is a counter, not a wall-clock marker, so a clock
    /// that was ahead (and then corrected) can't drop every later save.
    func testDeleteAllDoesNotDependOnTheClock() throws {
        let (id, partial) = try prepareSave()
        store.deleteAll()
        // As if that ran with the clock a month ahead.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(30 * 86_400)],
            ofItemAtPath: paths.recordingsGenerationFile.path
        )
        try Self.syntheticWAV().write(to: partial)
        XCTAssertTrue(try store.commit(partialAt: partial, id: id, bundleID: nil, generation: store.generation()))
        XCTAssertEqual(store.generation(), 1)
    }

    func testASaveForAnAppExcludedFromHistoryIsDropped() throws {
        let (id, partial) = try prepareSave()
        var config = try ConfigStore(paths: paths).load()
        config.insights = InsightsConfig(excludedApps: [
            AppExclusion(bundleID: "com.example.Secrets", excludeFromInsights: false, skipSessionHistory: true)
        ])
        try ConfigStore(paths: paths).save(config)
        XCTAssertFalse(try store.commit(partialAt: partial, id: id, bundleID: "com.example.Secrets", generation: store.generation()))
    }

    // MARK: Exclusion

    func testRecordingsAreOffByDefault() {
        XCTAssertEqual(VoxConfig().output.recordingRetention, .off)
        XCTAssertFalse(VoxConfig().keepsRecording(for: nil))
    }

    func testAppsExcludedFromHistoryNeverKeepAudio() {
        var config = VoxConfig()
        config.output.keepRecordings = .thirtyDays
        config.insights = InsightsConfig(excludedApps: [
            AppExclusion(bundleID: "com.example.Secrets", excludeFromInsights: false, skipSessionHistory: true),
            AppExclusion(bundleID: "com.example.StatsOnly", excludeFromInsights: true, skipSessionHistory: false),
        ])
        XCTAssertTrue(config.keepsRecording(for: nil), "popover dictation: no app, no rule")
        XCTAssertTrue(config.keepsRecording(for: "com.example.Editor"))
        XCTAssertFalse(config.keepsRecording(for: "com.example.Secrets"))
        XCTAssertFalse(config.keepsRecording(for: "COM.EXAMPLE.SECRETS"), "bundle ids match case-insensitively")
        // Excluded from Insights only: the transcript is still in history.
        XCTAssertTrue(config.keepsRecording(for: "com.example.StatsOnly"))

        config.output.keepSessionHistory = false
        XCTAssertFalse(config.keepsRecording(for: "com.example.Editor"), "no history entry to file the audio under")
    }

    // MARK: Config

    func testKeepRecordingsConfigKeyAndDecoding() throws {
        var config = VoxConfig()
        try ConfigKeys.set("output.keep_recordings", to: "7d", in: &config)
        XCTAssertEqual(config.output.keepRecordings, .sevenDays)
        XCTAssertEqual(try ConfigKeys.get("output.keep_recordings", from: config), "7d")
        try ConfigKeys.set("output.keep_recordings", to: "forever", in: &config)
        XCTAssertEqual(config.output.recordingRetention, .forever)
        try ConfigKeys.set("output.keep_recordings", to: "off", in: &config)
        XCTAssertEqual(config.output.keepRecordings, .off)
        XCTAssertThrowsError(try ConfigKeys.set("output.keep_recordings", to: "fortnight", in: &config))

        // A newer build's value survives a round trip and doesn't record.
        let json = #"{"destination":"clipboard","keepSessionHistory":true,"keepRecordings":"90d"}"#
        let decoded = try VoxJSON.decoder().decode(OutputConfig.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.recordingRetention.rawValue, "90d")
        XCTAssertFalse(decoded.recordingRetention.isOn)
        let reencoded = try VoxJSON.decoder().decode(OutputConfig.self, from: VoxJSON.encoder().encode(decoded))
        XCTAssertEqual(reencoded.keepRecordings?.rawValue, "90d")
    }

    func testResolvesASessionByIDOrUniquePrefix() throws {
        let a = UUID(uuidString: "AAAA1111-0000-0000-0000-000000000001")!
        let b = UUID(uuidString: "AAAA2222-0000-0000-0000-000000000002")!
        let noAudio = UUID()
        try addRecording(a)
        try addRecording(b)
        let entries = [entry(a), entry(b), entry(noAudio)]
        XCTAssertEqual(try RecordingSessions.resolve(a.uuidString.lowercased(), entries: entries, store: store), a)
        XCTAssertEqual(try RecordingSessions.resolve("aaaa2", entries: entries, store: store), b)
        XCTAssertThrowsError(try RecordingSessions.resolve("AAAA", entries: entries, store: store))
        XCTAssertThrowsError(try RecordingSessions.resolve(noAudio.uuidString, entries: entries, store: store))
    }

    // MARK: Eval

    func testEvalComparesTwoModelsOnSessionsWithKeptAudio() async throws {
        let one = entry(text: "one"), two = entry(text: "two"), three = entry(text: "three"), noAudio = entry()
        for item in [one, two, three] { try addRecording(item.id) }
        let entries = [one, two, three, noAudio]
        // A fake engine: each synthetic recording "says" a fixed sentence,
        // which the smaller model gets slightly wrong.
        let spoken: [UUID: [String: String]] = [
            one.id: ["small.en": "Push the branch, then open a pull request.", "base.en": "push the branch then open a pull request"],
            two.id: ["small.en": "Ship the Lightswitch build today", "base.en": "Ship the light switch build"],
            three.id: ["small.en": "Ignored", "base.en": "Ignored"],
        ]
        let calls = CallLog()
        let report = await RecordingEval.run(
            entries: entries, store: store, modelA: "small.en", modelB: "base.en",
            transcribe: { url, model in
                await calls.add(model)
                let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)!
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
                if id == three.id, model == "base.en" { throw VoxError(code: .transcription, message: "decode failed") }
                return spoken[id]![model]!
            }
        )
        XCTAssertEqual(report.sessions.map(\.id), [one.id, two.id, three.id], "no audio, no comparison")
        // Each model runs over every session before the next loads.
        let order = await calls.models
        XCTAssertEqual(order, ["small.en", "small.en", "small.en", "base.en", "base.en", "base.en"])

        XCTAssertEqual(report.sessions[0].score?.edits, 0, "case and punctuation don't count")
        XCTAssertEqual(report.sessions[0].diff, "push the branch then open a pull request")
        // Lightswitch → light switch (1 sub + 1 insert), "today" deleted.
        XCTAssertEqual(report.sessions[1].score, WordDiff.Score(words: 5, substitutions: 1, insertions: 1, deletions: 1))
        XCTAssertEqual(report.sessions[1].diff, "Ship the [-Lightswitch-] {+light switch+} build [-today-]")
        XCTAssertEqual(report.sessions[2].errorB, "decode failed")
        XCTAssertNil(report.sessions[2].score)

        XCTAssertEqual(report.compared, 2)
        XCTAssertEqual(report.identical, 1)
        XCTAssertEqual(report.failed, 1)
        XCTAssertEqual(report.total.words, 13)
        XCTAssertEqual(report.wer, 3.0 / 13.0, accuracy: 1e-9)
    }

    func testEvalLimitTakesTheNewestSessions() throws {
        let newer = entry(), older = entry()
        try addRecording(newer.id)
        try addRecording(older.id)
        XCTAssertEqual(RecordingEval.candidates(entries: [newer, older], store: store, limit: 1).map(\.id), [newer.id])
    }

    func testWordErrorRate() {
        XCTAssertEqual(WordDiff.score(reference: "", hypothesis: "").wer, 0)
        XCTAssertEqual(WordDiff.score(reference: "a b c d", hypothesis: "a x c d").wer, 0.25)
        XCTAssertEqual(WordDiff.score(reference: "a b", hypothesis: "a b c d").insertions, 2)
        XCTAssertEqual(WordDiff.render(WordDiff.align(reference: "the cat sat", hypothesis: "the bat sat")), "the [-cat-] {+bat+} sat")
        XCTAssertEqual(WordDiff.score(reference: "don't stop", hypothesis: "Don't stop!").edits, 0)
    }
}

private actor CallLog {
    var models: [String] = []
    func add(_ model: String) { models.append(model) }
}
