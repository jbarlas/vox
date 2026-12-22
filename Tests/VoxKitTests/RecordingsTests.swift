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
        try addRecording(fresh, age: 3600, now: now)
        try addRecording(week, age: 8 * 86_400, now: now)
        try addRecording(month, age: 31 * 86_400, now: now)
        let ids: Set = [fresh, week, month]

        var result = store.sweep(retention: .thirtyDays, keptIDs: ids, now: now)
        XCTAssertEqual(result.expired, 1)
        XCTAssertEqual(store.ids(), [fresh, week])

        result = store.sweep(retention: .sevenDays, keptIDs: ids, now: now)
        XCTAssertEqual(result.expired, 1)
        XCTAssertEqual(store.ids(), [fresh])
    }

    func testForeverKeepsOldRecordingsAndOffDeletesThemAll() throws {
        let now = Date()
        let old = UUID(), fresh = UUID()
        try addRecording(old, age: 400 * 86_400, now: now)
        try addRecording(fresh, now: now)
        XCTAssertEqual(store.sweep(retention: .forever, keptIDs: [old, fresh], now: now).total, 0)
        XCTAssertEqual(store.ids(), [old, fresh])

        XCTAssertEqual(store.sweep(retention: .off, keptIDs: [old, fresh], now: now).expired, 2)
        XCTAssertTrue(store.ids().isEmpty)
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

        let result = store.sweep(retention: .forever, keptIDs: [], now: now)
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

    func testRemovingAnEntryDeletesItsRecording() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        let keep = entry(), drop = entry()
        for item in [keep, drop] {
            try history.append(item)
            try addRecording(item.id)
        }
        try history.remove(ids: [drop.id])
        XCTAssertEqual(try history.entries().map(\.id), [keep.id])
        XCTAssertEqual(store.ids(), [keep.id])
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
            $0.id = UUID()  // ignored: the id is the recording's key
        })
        XCTAssertEqual(try history.entries().first?.rawTranscript, "the re-transcribed text")
        XCTAssertEqual(try history.entries().first?.id, item.id)
        XCTAssertTrue(store.hasRecording(item.id))
        XCTAssertFalse(try history.update(id: UUID()) { _ in })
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
        XCTAssertNil(config.output.keepRecordings)
        XCTAssertThrowsError(try ConfigKeys.set("output.keep_recordings", to: "fortnight", in: &config))

        // Older files lack the key; a newer build's value reads as off.
        let json = #"{"destination":"clipboard","keepSessionHistory":true,"keepRecordings":"90d"}"#
        let decoded = try VoxJSON.decoder().decode(OutputConfig.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.recordingRetention, .off)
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
