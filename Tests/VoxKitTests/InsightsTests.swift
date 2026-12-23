import XCTest

@testable import VoxKit

/// All data here is synthetic.
final class InsightsTextTests: XCTestCase {
    func testWordCountIgnoresPunctuationAndNoise() {
        XCTAssertEqual(InsightsText.wordCount("Hello, world — it's 10:30 now."), 5)
        XCTAssertEqual(InsightsText.wordCount("[BLANK_AUDIO]"), 0)
        XCTAssertEqual(InsightsText.wordCount("  ... — "), 0)
        XCTAssertEqual(InsightsText.wordCount(""), 0)
    }

    func testFillerCountMatchesCleanupRules() {
        XCTAssertEqual(TextCleanup.fillerCount(in: "Um, I think, uh, we should ship it."), 2)
        // Contextual: only when set off by punctuation.
        XCTAssertEqual(TextCleanup.fillerCount(in: "So, like, we should go."), 2)
        XCTAssertEqual(TextCleanup.fillerCount(in: "I like that idea so much."), 0)
        XCTAssertEqual(TextCleanup.fillerCount(in: "It was, you know, broken."), 2)
    }

    func testTopicNormalization() {
        XCTAssertEqual(InsightsText.normalizeTopic("  Code   Review. "), "code review")
        XCTAssertEqual(InsightsText.normalizeTopic("EMAIL"), "email")
    }
}

final class InsightsAggregatorTests: XCTestCase {
    var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// Sunday 2026-12-20 16:15 UTC.
    let now = ISO8601DateFormatter().date(from: "2026-12-20T16:15:00Z")!

    func day(_ offset: Int, hour: Int = 10) -> Date {
        let start = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .hour, value: hour, to: calendar.date(byAdding: .day, value: offset, to: start)!)!
    }

    func row(
        _ dayOffset: Int, words: Int = 30, audioMs: Int = 15_000, stop: StopReason = .manual,
        silenceMs: Int? = 2_000, app: String? = nil, fillers: Int = 0
    ) -> InsightsRow {
        InsightsRow(
            startedAt: day(dayOffset), audioMs: audioMs, stopReason: stop, silenceTimeoutMs: silenceMs,
            words: words, rawWords: words + fillers, fillers: fillers,
            app: app.map { AppRef(bundleID: "com.example.\($0.lowercased())", name: $0) },
            source: .hotkey, mode: "raw", modeKind: .raw
        )
    }

    func testSpeakingTimeSubtractsSilenceTimeoutOnlyForSilenceStops() {
        XCTAssertEqual(InsightsAggregator.speakingMs(of: row(0, audioMs: 10_000, stop: .silence)), 8_000)
        XCTAssertEqual(InsightsAggregator.speakingMs(of: row(0, audioMs: 10_000, stop: .manual)), 10_000)
        XCTAssertEqual(InsightsAggregator.speakingMs(of: row(0, audioMs: 1_000, stop: .silence)), 0)
    }

    func testWPMIsWeightedAndSkipsShortSessions() {
        let rows = [
            row(0, words: 60, audioMs: 30_000),  // 120 wpm, 0.5 min
            row(0, words: 150, audioMs: 60_000),  // 150 wpm, 1 min
            row(0, words: 2, audioMs: 30_000),  // < 3 words: excluded
            row(0, words: 10, audioMs: 1_500),  // < 2 s: excluded
        ]
        let totals = InsightsAggregator.totals(rows)
        XCTAssertEqual(totals.sessions, 4)
        XCTAssertEqual(totals.words, 222)
        // (60 + 150) / 1.5 min, not the mean of 120 and 150.
        XCTAssertEqual(totals.avgWpm!, 140, accuracy: 0.001)
    }

    func testWPMUsesSpeakingTimeAfterSilenceStop() {
        let totals = InsightsAggregator.totals([row(0, words: 100, audioMs: 62_000, stop: .silence, silenceMs: 2_000)])
        XCTAssertEqual(totals.avgWpm!, 100, accuracy: 0.001)
    }

    func testWPMUsesSpokenRawWordsNotModeOutput() {
        // An LLM mode tripled the text; speaking speed is whisper's count.
        var expanded = row(0, words: 300, audioMs: 60_000)
        expanded.rawWords = 100
        XCTAssertEqual(InsightsAggregator.wpm(of: expanded)!, 100, accuracy: 0.001)
        XCTAssertEqual(InsightsAggregator.totals([expanded]).avgWpm!, 100, accuracy: 0.001)
        XCTAssertEqual(InsightsAggregator.totals([expanded]).words, 300)
        // Rows without a raw count fall back to the delivered count.
        expanded.rawWords = nil
        XCTAssertEqual(InsightsAggregator.wpm(of: expanded)!, 300, accuracy: 0.001)
    }

    func testShortSessionGateUsesSpeakingTimeAfterSilence() {
        // 2.3 s of audio ending on a 2 s silence is 0.3 s of speech: excluded,
        // not scored at 800 WPM.
        let blip = row(0, words: 4, audioMs: 2_300, stop: .silence, silenceMs: 2_000)
        XCTAssertFalse(InsightsAggregator.isWPMEligible(blip))
        XCTAssertNil(InsightsAggregator.wpm(of: blip))
        XCTAssertNil(InsightsAggregator.totals([blip]).avgWpm)
        // Same audio stopped by hand is 2.3 s of speech: counted.
        XCTAssertNotNil(InsightsAggregator.wpm(of: row(0, words: 4, audioMs: 2_300, stop: .manual)))
    }

    func testPendingIDsSkipExcludedAppsRetroactively() {
        let slack = row(0, app: "Slack")
        let vault = row(-1, app: "Vault")
        let none = row(-2)
        let config = InsightsConfig(excludedApps: [AppExclusion(bundleID: "com.example.vault", excludeFromInsights: true)])
        XCTAssertEqual(InsightsAggregator.pendingIDs([slack, vault, none], analyses: [:], config: config), [slack.id, none.id])
        // "Don't keep in session history" alone does not stop analysis.
        let historyOnly = InsightsConfig(excludedApps: [AppExclusion(bundleID: "com.example.vault", excludeFromInsights: false, skipSessionHistory: true)])
        XCTAssertEqual(InsightsAggregator.pendingIDs([vault], analyses: [:], config: historyOnly), [vault.id])
    }

    func testRangesUseLocalDays() {
        let rows = [row(0), row(-1), row(-6), row(-7), row(-40)]
        func count(_ range: InsightsRange) -> Int {
            InsightsAggregator.rows(rows, in: range, now: now, calendar: calendar).count
        }
        XCTAssertEqual(count(.today), 1)
        XCTAssertEqual(count(.week), 3)
        XCTAssertEqual(count(.month), 4)
        XCTAssertEqual(count(.all), 5)
    }

    func testStreakCurrentMayEndYesterdayAndBestIsLongestRun() {
        // Run of 3 ending yesterday; older run of 4.
        let rows = [-1, -2, -3, -10, -11, -12, -13].map { row($0) }
        let streak = InsightsAggregator.streak(rows, now: now, calendar: calendar)
        XCTAssertEqual(streak.current, 3)
        XCTAssertEqual(streak.best, 4)
        XCTAssertEqual(streak.bestStart, "2026-12-07")
        XCTAssertEqual(streak.bestEnd, "2026-12-10")

        let broken = InsightsAggregator.streak([row(-2), row(-3)], now: now, calendar: calendar)
        XCTAssertEqual(broken.current, 0)
        XCTAssertEqual(broken.best, 2)
    }

    func testStreakIgnoresEmptyDictations() {
        let streak = InsightsAggregator.streak([row(0, words: 0)], now: now, calendar: calendar)
        XCTAssertEqual(streak.current, 0)
    }

    func testTopAppsSharesIgnoreAppLessSessionsAndFoldTheTail() {
        var rows = Array(repeating: row(0, app: "Slack"), count: 4)
        rows += Array(repeating: row(0, app: "Mail"), count: 3)
        rows += [row(0, app: "Notes"), row(0, app: "Terminal"), row(0, app: nil)]
        let top = InsightsAggregator.topApps(rows, limit: 2)
        XCTAssertEqual(top.map(\.name), ["Slack", "Mail", "Other"])
        XCTAssertEqual(top.map(\.sessions), [4, 3, 2])
        XCTAssertEqual(top[0].share, 4.0 / 9.0, accuracy: 0.0001)
        XCTAssertEqual(top[0].bundleId, "com.example.slack")
        XCTAssertNil(top[2].bundleId)
    }

    func testTopTopicsGroupFreeFormTopicsCaseInsensitively() {
        let rows = (0..<4).map { _ in row(0) }
        let analyses: [UUID: AnalysisRecord] = [
            rows[0].id: AnalysisRecord(id: rows[0].id, status: .analyzed, topic: "Code Review"),
            rows[1].id: AnalysisRecord(id: rows[1].id, status: .analyzed, topic: "code  review"),
            rows[2].id: AnalysisRecord(id: rows[2].id, status: .analyzed, topic: "groceries"),
            rows[3].id: AnalysisRecord(id: rows[3].id, status: .failed, attempts: 3),
        ]
        let topics = InsightsAggregator.topTopics(rows, analyses: analyses)
        XCTAssertEqual(topics, [
            InsightsTopicCount(topic: "code review", sessions: 2),
            InsightsTopicCount(topic: "groceries", sessions: 1),
        ])
    }

    /// Old ✓/✗ topic and summary marks still decode, and no longer count.
    func testAnalysisStatusIgnoresOldSpotCheckMarks() {
        let rows = (0..<5).map { _ in row(0) } + [row(0, words: 0)]
        let analyses: [UUID: AnalysisRecord] = [
            rows[0].id: AnalysisRecord(id: rows[0].id, status: .analyzed, topic: "a", topicVerdict: true, summaryVerdict: false),
            rows[1].id: AnalysisRecord(id: rows[1].id, status: .analyzed, topic: "b", topicVerdict: false),
            rows[2].id: AnalysisRecord(id: rows[2].id, status: .retry, attempts: 1),
            rows[3].id: AnalysisRecord(id: rows[3].id, status: .failed, attempts: 3),
        ]
        let status = InsightsAggregator.analysisStatus(rows, analyses: analyses)
        XCTAssertEqual(status.analyzed, 2)
        XCTAssertEqual(status.pending, 2)  // retry + never tried
        XCTAssertEqual(status.failed, 1)
        XCTAssertEqual(status.skipped, 1)  // no words, nothing to analyse
        XCTAssertEqual(status.categoryMoved, 0)
        XCTAssertNil(status.categoryMissRate)
    }

    func testReportIncludesPreviousRangeAndTypingComparison() {
        let rows = [row(0, words: 90, audioMs: 30_000), row(-8, words: 10, audioMs: 10_000)]
        let report = InsightsAggregator.report(
            rows: rows, analyses: [:], range: .week, now: now, calendar: calendar, dailyDays: 14
        )
        XCTAssertEqual(report.totals.words, 90)
        XCTAssertEqual(report.previousTotals?.words, 10)
        XCTAssertEqual(report.allTime.words, 100)
        XCTAssertEqual(report.daily.count, 14)
        XCTAssertEqual(report.daily.last?.date, "2026-12-20")
        XCTAssertEqual(report.since, "2026-12-14")
        XCTAssertEqual(report.typing.typingWpm, 40)
        XCTAssertTrue(report.typing.isAverage)
        XCTAssertEqual(report.typing.ratio!, 180.0 / 40.0, accuracy: 0.001)

        let own = InsightsAggregator.typing(avgWpm: 120, config: InsightsConfig(typingWPM: 60))
        XCTAssertFalse(own.isAverage)
        XCTAssertEqual(own.ratio, 2)
    }

    func testReportJSONUsesSnakeCaseKeys() throws {
        let report = InsightsAggregator.report(rows: [row(0, app: "Slack")], analyses: [:], range: .today, now: now, calendar: calendar)
        let json = try VoxJSON.string(report)
        for key in ["\"schema_version\":1", "\"avg_wpm\"", "\"speaking_ms\"", "\"top_apps\"", "\"bundle_id\"", "\"top_topics\""] {
            XCTAssertTrue(json.contains(key), "missing \(key)")
        }
    }

    func testRecentSearchMatchesSummaryTopicAndApp() {
        let rows = [row(0, app: "Slack"), row(-1, app: "Mail")]
        let analyses: [UUID: AnalysisRecord] = [
            rows[1].id: AnalysisRecord(id: rows[1].id, status: .analyzed, topic: "invoices", summary: "Asks for the venue invoice."),
        ]
        XCTAssertEqual(InsightsAggregator.recent(rows, analyses: analyses).map(\.id), [rows[0].id, rows[1].id])
        XCTAssertEqual(InsightsAggregator.recent(rows, analyses: analyses, matching: "VENUE").map(\.id), [rows[1].id])
        XCTAssertEqual(InsightsAggregator.recent(rows, analyses: analyses, matching: "slack").map(\.id), [rows[0].id])
        XCTAssertTrue(InsightsAggregator.recent(rows, analyses: analyses, matching: "nothing").isEmpty)
    }

    /// History's "All apps" menu narrows by bundle ID, case-insensitively.
    func testAppFilterNarrowsRowsByBundleID() {
        let rows = [row(0, app: "Mail"), row(0, app: "Slack"), row(-1, app: "Mail"), row(0)]
        let mail = InsightsAggregator.rows(rows, in: .week, now: now, calendar: calendar, bundleID: "COM.EXAMPLE.MAIL")
        XCTAssertEqual(mail.map(\.id), [rows[0].id, rows[2].id])
        XCTAssertEqual(InsightsAggregator.rows(rows, in: .week, now: now, calendar: calendar).count, 4)
    }
}

final class InsightsStoreTests: XCTestCase {
    var directory: URL!
    var paths: VoxPaths!
    var store: InsightsStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-insights-\(UUID().uuidString)")
        paths = VoxPaths(supportDirectory: directory)
        store = InsightsStore(paths: paths)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRowsRoundTripAndCorruptLinesAreSkipped() throws {
        let row = InsightsRow(
            startedAt: Date(timeIntervalSince1970: 1_800_000_000), audioMs: 5_000, words: 12,
            app: AppRef(bundleID: "com.example.app", name: "App"), source: .hotkey
        )
        try store.append(row)
        let handle = try FileHandle(forWritingTo: paths.insightsFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{not json\n".utf8))
        try handle.close()
        try store.append(InsightsRow(startedAt: Date(), words: 1))

        let rows = store.rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0], row)
        let text = try String(contentsOf: paths.insightsFile, encoding: .utf8)
        XCTAssertTrue(text.contains("\"bundle_id\":\"com.example.app\""))
    }

    /// A pill start must survive a build from before the pill: such a build
    /// drops any row it can't decode, and its next compaction rewrites the
    /// file without it. So `.pill` is written as `popover` + `via`.
    func testPillRowsStayReadableByBuildsWithoutThePill() throws {
        let row = InsightsRow(startedAt: Date(timeIntervalSince1970: 1_800_000_000), words: 4, source: .pill)
        try store.append(row)
        let line = try String(contentsOf: paths.insightsFile, encoding: .utf8)
        XCTAssertTrue(line.contains(#""source":"popover""#), line)
        XCTAssertTrue(line.contains(#""via":"pill""#), line)
        XCTAssertFalse(line.contains(#""source":"pill""#), line)

        // Decoded as a pre-pill build would: its source enum has no `pill`,
        // and it has no `via` field.
        enum OldSource: String, Codable { case hotkey, popover, cli, backfill }
        struct OldRow: Codable { var id: UUID; var startedAt: Date; var source: OldSource? }
        let old = try InsightsStore.makeDecoder().decode(OldRow.self, from: Data(line.utf8))
        XCTAssertEqual(old.source, .popover)

        // This build reads it back as the pill, through a compaction too.
        XCTAssertEqual(store.rows().first?.source, .pill)
        try store.compact(retentionDays: nil)
        XCTAssertEqual(store.rows(), [row])

        var other = row
        other.source = .hotkey
        XCTAssertNil(other.via, "changing the source clears via")
    }

    /// A source from a later build still decodes (as nil here) and is
    /// written back unchanged, rather than dropping the row.
    func testAnUnknownSourceKeepsItsRowAndItsValue() throws {
        let line = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","started_at":1800000000,"words":5,"source":"watch"}"# + "\n"
        try paths.createSupportDirectories()
        try Data(line.utf8).write(to: paths.insightsFile)
        XCTAssertEqual(store.rows().count, 1)
        XCTAssertNil(store.rows().first?.source)
        try store.compact(retentionDays: nil)
        let text = try String(contentsOf: paths.insightsFile, encoding: .utf8)
        XCTAssertTrue(text.contains(#""source":"watch""#), text)
    }

    func testNewRowsUseEpochDatesAndOldISORowsStillRead() throws {
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","started_at":"2026-12-01T10:00:00Z","words":5,"app":{"bundle_id":"com.a","name":"A"}}"# + "\n"
        try paths.createSupportDirectories()
        try Data(old.utf8).write(to: paths.insightsFile)
        try store.append(InsightsRow(startedAt: Date(timeIntervalSince1970: 1_800_000_000.5), words: 3))
        let rows = store.rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].startedAt, ISO8601.date(from: "2026-12-01T10:00:00Z"))
        XCTAssertEqual(rows[0].app?.bundleID, "com.a")
        XCTAssertEqual(rows[1].startedAt.timeIntervalSince1970, 1_800_000_000.5, accuracy: 0.001)
        let text = try String(contentsOf: paths.insightsFile, encoding: .utf8)
        XCTAssertTrue(text.contains("\"started_at\":1800000000.5"))
    }

    /// Not a benchmark: guards against the stats path regressing to
    /// seconds on a long history (the pane recomputes on every refresh).
    func testTwentyThousandRowsReadAndAggregateQuickly() throws {
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        var data = Data()
        let encoder = InsightsStore.makeEncoder()
        var rows: [InsightsRow] = []
        for index in 0..<20_000 {
            let row = InsightsRow(
                startedAt: start.addingTimeInterval(Double(index) * 1_500), audioMs: 12_000, stopReason: .silence,
                silenceTimeoutMs: 2_000, words: 30, rawWords: 32, fillers: 1,
                app: AppRef(bundleID: "com.example.app\(index % 12)", name: "App \(index % 12)"), source: .hotkey,
                mode: "raw", modeKind: .raw
            )
            rows.append(row)
            data.append(try encoder.encode(row))
            data.append(0x0A)
        }
        try paths.createSupportDirectories()
        try data.write(to: paths.insightsFile)
        for row in rows.prefix(10_000) {
            try store.appendAnalysis(AnalysisRecord(id: row.id, status: .analyzed, topic: "topic \(row.startedAt.timeIntervalSince1970.truncatingRemainder(dividingBy: 7))", summary: "Synthetic."))
        }

        let clock = Date()
        let loaded = store.rows()
        let analyses = store.analyses()
        let report = InsightsAggregator.report(rows: loaded, analyses: analyses, range: .all, now: start.addingTimeInterval(30_000_000))
        let pending = InsightsAggregator.pendingIDs(loaded, analyses: analyses, config: .default)
        let elapsed = Date().timeIntervalSince(clock)

        XCTAssertEqual(loaded.count, 20_000)
        XCTAssertEqual(report.totals.sessions, 20_000)
        XCTAssertEqual(pending.count, 10_000)
        // Generous for a debug build on CI; the release build is far faster.
        XCTAssertLessThan(elapsed, 10, "read + aggregate took \(elapsed) s")
        print("InsightsPerf: 20k rows + 10k analyses read and aggregated in \(String(format: "%.2f", elapsed)) s")
    }

    func testStatsRowsCarryNoTranscriptText() throws {
        let result = RecordResult(
            transcript: "Secret plans for Thursday.", rawTranscript: "um secret plans for thursday",
            mode: "cleanup", modeKind: .cleanup, model: "base.en", language: "en",
            durationMs: 4_000, audioDurationMs: 3_000, stopReason: .silence,
            startedAt: Date(), finishedAt: Date(), timings: RecordTimings()
        )
        let recorder = InsightsRecorder(store: store, config: VoxConfig())
        let written = recorder.record(result: result, id: UUID(), app: nil, source: .popover)
        XCTAssertEqual(written?.words, 4)
        XCTAssertEqual(written?.rawWords, 5)
        XCTAssertEqual(written?.fillers, 1)
        XCTAssertEqual(written?.silenceTimeoutMs, 2_000)
        let text = try String(contentsOf: paths.insightsFile, encoding: .utf8)
        XCTAssertFalse(text.lowercased().contains("secret"))
    }

    func testRecorderHonoursExclusionsAndAppToggle() {
        let result = RecordResult(
            transcript: "hello there friend", rawTranscript: "hello there friend", mode: "raw", modeKind: .raw,
            model: "base.en", language: "en", durationMs: 1, audioDurationMs: 3_000, stopReason: .manual,
            startedAt: Date(), finishedAt: Date(), timings: RecordTimings()
        )
        var config = VoxConfig()
        config.insights = InsightsConfig(excludedApps: [
            AppExclusion(bundleID: "com.example.vault", excludeFromInsights: true, skipSessionHistory: false),
            AppExclusion(bundleID: "com.example.chat", excludeFromInsights: false, skipSessionHistory: true),
        ])
        var recorder = InsightsRecorder(store: store, config: config)
        let vault = AppRef(bundleID: "com.example.vault", name: "Vault")
        let chat = AppRef(bundleID: "com.example.chat", name: "Chat")
        XCTAssertNil(recorder.record(result: result, id: UUID(), app: vault, source: .hotkey))
        XCTAssertTrue(recorder.keepsSessionHistory(app: vault))
        XCTAssertNotNil(recorder.record(result: result, id: UUID(), app: chat, source: .hotkey))
        XCTAssertFalse(recorder.keepsSessionHistory(app: chat))
        XCTAssertTrue(recorder.keepsSessionHistory(app: nil))

        config.insights?.recordApp = false
        recorder = InsightsRecorder(store: store, config: config)
        XCTAssertNil(recorder.record(result: result, id: UUID(), app: chat, source: .hotkey)?.app)

        config.insights?.enabled = false
        recorder = InsightsRecorder(store: store, config: config)
        XCTAssertNil(recorder.record(result: result, id: UUID(), app: nil, source: .hotkey))
        XCTAssertEqual(store.rows().count, 2)
    }

    func testLatestAnalysisWins() throws {
        let id = UUID()
        try store.appendAnalysis(AnalysisRecord(id: id, status: .retry, attempts: 1))
        try store.appendAnalysis(AnalysisRecord(id: id, status: .analyzed, topic: "planning", summary: "Moves a meeting."))
        let record = try XCTUnwrap(store.analyses()[id])
        XCTAssertEqual(record.status, .analyzed)
        XCTAssertEqual(record.topic, "planning")
    }

    func testCompactionDropsOldRowsAndOrphanedAnalyses() throws {
        let now = Date()
        let old = InsightsRow(startedAt: now.addingTimeInterval(-40 * 86_400), words: 3)
        let fresh = InsightsRow(startedAt: now.addingTimeInterval(-1 * 86_400), words: 3)
        try store.append(old)
        try store.append(fresh)
        try store.appendAnalysis(AnalysisRecord(id: old.id, status: .analyzed, topic: "x"))
        try store.appendAnalysis(AnalysisRecord(id: fresh.id, status: .retry, attempts: 1))
        try store.appendAnalysis(AnalysisRecord(id: fresh.id, status: .analyzed, topic: "y"))

        try store.compact(retentionDays: nil, now: now)
        XCTAssertEqual(store.rows().count, 2)

        try store.compact(retentionDays: 30, now: now)
        XCTAssertEqual(store.rows().map(\.id), [fresh.id])
        XCTAssertEqual(Array(store.analyses().keys), [fresh.id])
        let lines = try String(contentsOf: paths.insightsAnalysisFile, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
    }

    func testDeleteAllKeepsSessionHistoryAndBlocksBackfill() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        let entry = SessionEntry(
            startedAt: Date(), transcript: "one two three four", rawTranscript: "one two three four",
            mode: "raw", model: "base.en", stopReason: .manual, audioDurationMs: 4_000
        )
        try history.append(entry)
        XCTAssertEqual(try store.backfillIfNeeded(from: { (try? history.entries()) ?? [] }, silenceTimeoutSeconds: 2), 1)
        XCTAssertEqual(store.rows().first?.id, entry.id)
        XCTAssertEqual(store.rows().first?.source, .backfill)
        // Backfill runs once only.
        XCTAssertEqual(try store.backfillIfNeeded(from: { (try? history.entries()) ?? [] }, silenceTimeoutSeconds: 2), 0)

        try store.deleteAll()
        XCTAssertTrue(store.rows().isEmpty)
        XCTAssertEqual(try history.entries().count, 1)
        XCTAssertEqual(try store.backfillIfNeeded(from: { (try? history.entries()) ?? [] }, silenceTimeoutSeconds: 2), 0)
    }

    func testEmptyHistoryDoesNotMarkBackfillDone() throws {
        XCTAssertEqual(try store.backfillIfNeeded(from: { [] }, silenceTimeoutSeconds: 2), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.insightsBackfillMarker.path))
    }

    func testBackfillSkipsFailedRecordings() {
        let failed = SessionEntry(startedAt: Date(), mode: "raw", model: "base.en", error: VoxError(code: .audio, message: "no mic"))
        XCTAssertNil(InsightsRow(backfilling: failed, silenceTimeoutSeconds: 2))
    }

    func testForgetByPredicate() throws {
        let a = InsightsRow(startedAt: Date(), words: 3, app: AppRef(bundleID: "com.a", name: "A"))
        let b = InsightsRow(startedAt: Date(), words: 3, app: AppRef(bundleID: "com.b", name: "B"))
        try store.append(a)
        try store.append(b)
        try store.appendAnalysis(AnalysisRecord(id: a.id, status: .analyzed, topic: "x"))
        try store.forget { $0.app?.bundleID == "com.a" }
        XCTAssertEqual(store.rows().map(\.id), [b.id])
        XCTAssertTrue(store.analyses().isEmpty)
    }
}

final class InsightsPromptTests: XCTestCase {
    func testParsesPlainJSON() {
        XCTAssertEqual(
            InsightsPrompt.parse(#"{"topic": "Code Review", "summary": "Asks for a test."}"#),
            ParsedAnalysis(topic: "code review", summary: "Asks for a test.")
        )
    }

    func testParsesFencedJSONWithChatter() {
        let reply = """
            Sure! Here is the JSON:
            ```json
            {"topic": "meeting planning", "summary": "Moves the sync to {10:30}."}
            ```
            """
        XCTAssertEqual(InsightsPrompt.parse(reply), ParsedAnalysis(topic: "meeting planning", summary: "Moves the sync to {10:30}."))
    }

    func testTopicIsCappedAtThreeWordsAndSummaryOptional() {
        XCTAssertEqual(
            InsightsPrompt.parse(#"{"topic": "a very long topic name"}"#),
            ParsedAnalysis(topic: "a very long", summary: nil)
        )
    }

    func testRejectsMissingTopicOrNonJSON() {
        XCTAssertNil(InsightsPrompt.parse("I can't do that."))
        XCTAssertNil(InsightsPrompt.parse(#"{"summary": "no topic"}"#))
        XCTAssertNil(InsightsPrompt.parse(#"{"topic": "unterminated"#))
    }

    func testUserTextWrapsTranscript() {
        XCTAssertEqual(InsightsPrompt.userText(transcript: "hi"), "<transcript>hi</transcript>")
    }
}

final class InsightsAnalyzerTests: XCTestCase {
    struct FakeClient: ChatCompletionClient {
        let reply: @Sendable (ChatCompletionRequest) async throws -> String
        func complete(_ request: ChatCompletionRequest) async throws -> String { try await reply(request) }
    }

    final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    var directory: URL!
    var store: InsightsStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-analyzer-\(UUID().uuidString)")
        store = InsightsStore(paths: VoxPaths(supportDirectory: directory))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func analyzer(texts: [UUID: String], reply: @escaping @Sendable (ChatCompletionRequest) async throws -> String) -> InsightsAnalyzer {
        InsightsAnalyzer(
            store: store,
            llm: LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: "phi4-mini"),
            transcripts: { texts },
            clientFactory: { _ in FakeClient(reply: reply) }
        )
    }

    func testAnalyzesPendingRowsWithTemperatureZeroAndNoCap() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        let seen = Box<ChatCompletionRequest?>(nil)
        let outcome = try await analyzer(texts: [row.id: "please review the pull request"]) { request in
            seen.value = request
            return #"{"topic":"code review","summary":"Asks for a review."}"#
        }.run()
        XCTAssertEqual(outcome.analyzed, 1)
        XCTAssertEqual(seen.value?.temperature, 0)
        XCTAssertNil(seen.value?.maxOutputTokens)
        XCTAssertEqual(seen.value?.userText, "<transcript>please review the pull request</transcript>")
        XCTAssertEqual(store.analyses()[row.id]?.topic, "code review")
        XCTAssertEqual(store.analyses()[row.id]?.llmModel, "phi4-mini")
        // Nothing left to do.
        let again = try await analyzer(texts: [row.id: "x"]) { _ in XCTFail("no request expected"); return "" }.run()
        XCTAssertEqual(again, InsightsAnalyzer.Outcome())
    }

    func testAResultThatCannotBeSavedStopsThePass() async throws {
        let first = InsightsRow(startedAt: Date(), words: 5)
        let second = InsightsRow(startedAt: Date().addingTimeInterval(1), words: 5)
        try store.append(first)
        try store.append(second)
        // A read-only analysis log: every append fails.
        let log = VoxPaths(supportDirectory: directory).insightsAnalysisFile
        try Data().write(to: log)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: log.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: log.path) }
        let requests = Box(0)
        do {
            _ = try await analyzer(texts: [first.id: "one", second.id: "two"]) { _ in
                requests.value += 1
                return #"{"topic":"t","summary":"s"}"#
            }.run()
            XCTFail("a failed save must not count as analyzed")
        } catch {}
        XCTAssertEqual(requests.value, 1, "stops at the first unsaved result instead of paying for more")
    }

    func testNonJSONIsRetriedThenMarkedFailedAfterThreeTries() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        let make = { self.analyzer(texts: [row.id: "hello there"]) { _ in "I am a teapot" } }
        var outcome = try await make().run()
        XCTAssertEqual(outcome.retrying, 1)
        XCTAssertEqual(store.analyses()[row.id]?.status, .retry)
        outcome = try await make().run()
        XCTAssertEqual(outcome.retrying, 1)
        outcome = try await make().run()
        XCTAssertEqual(outcome.failed, 1)
        XCTAssertEqual(store.analyses()[row.id]?.status, .failed)
        XCTAssertEqual(store.analyses()[row.id]?.attempts, 3)
        // Failed is terminal: not retried in a loop.
        XCTAssertTrue(make().pendingIDs().isEmpty)
    }

    func testMissingTranscriptIsSkipped() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        let outcome = try await analyzer(texts: [:]) { _ in "{}" }.run()
        XCTAssertEqual(outcome.skipped, 1)
        XCTAssertEqual(store.analyses()[row.id]?.status, .skipped)
    }

    func testCancellationDoesNotCountAsAnAttempt() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        let analyzer = analyzer(texts: [row.id: "hello there"]) { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return #"{"topic":"x"}"#
        }
        let task = Task { try await analyzer.run() }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let outcome = try await task.value
        XCTAssertTrue(outcome.cancelled)
        XCTAssertNil(store.analyses()[row.id])
    }

    func testReanalyzeReplacesResultAndClearsVerdicts() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        try store.appendAnalysis(AnalysisRecord(id: row.id, status: .analyzed, topic: "old", topicVerdict: false))
        let outcome = try await analyzer(texts: [row.id: "hello there"]) { _ in #"{"topic":"new"}"# }.run(ids: [row.id])
        XCTAssertEqual(outcome.analyzed, 1)
        XCTAssertEqual(store.analyses()[row.id]?.topic, "new")
        XCTAssertNil(store.analyses()[row.id]?.topicVerdict)
    }

    func testReanalyzeWithSameResultKeepsMarks() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        try store.appendAnalysis(AnalysisRecord(id: row.id, status: .analyzed, topic: "same", summary: "Same.", topicVerdict: true, summaryVerdict: false))
        _ = try await analyzer(texts: [row.id: "hello there"]) { _ in #"{"topic":"same","summary":"Same."}"# }.run(ids: [row.id])
        XCTAssertEqual(store.analyses()[row.id]?.topicVerdict, true)
        XCTAssertEqual(store.analyses()[row.id]?.summaryVerdict, false)
    }

    func testFailedReanalyzeKeepsPreviousGoodResult() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        let good = AnalysisRecord(id: row.id, status: .analyzed, topic: "planning", summary: "Moves a meeting.", topicVerdict: true)
        try store.appendAnalysis(good)
        let outcome = try await analyzer(texts: [row.id: "hello there"]) { _ in "not json" }.run(ids: [row.id])
        XCTAssertEqual(outcome.keptPrevious, 1)
        XCTAssertEqual(store.analyses()[row.id]?.topic, "planning")
        XCTAssertEqual(store.analyses()[row.id]?.topicVerdict, true)
        // Transcript gone from history: the good result is kept too.
        let gone = try await analyzer(texts: [:]) { _ in "{}" }.run(ids: [row.id])
        XCTAssertEqual(gone.skipped, 1)
        XCTAssertEqual(store.analyses()[row.id]?.status, .analyzed)
    }

    func testExcludedAppsAreNeverSentEvenWhenExplicitlyRequested() async throws {
        let vault = InsightsRow(startedAt: Date(), words: 5, app: AppRef(bundleID: "com.example.vault", name: "Vault"))
        let notes = InsightsRow(startedAt: Date().addingTimeInterval(-60), words: 5, app: AppRef(bundleID: "com.example.notes", name: "Notes"))
        try store.append(vault)
        try store.append(notes)
        let sent = Box<[String]>([])
        let analyzer = InsightsAnalyzer(
            store: store,
            llm: LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: "phi4-mini"),
            config: InsightsConfig(excludedApps: [AppExclusion(bundleID: "COM.EXAMPLE.VAULT", excludeFromInsights: true)]),
            transcripts: { [vault.id: "vault secret", notes.id: "grocery list"] },
            clientFactory: { _ in FakeClient { request in sent.value.append(request.userText); return #"{"topic":"x"}"# } }
        )
        XCTAssertEqual(analyzer.pendingIDs(), [notes.id])
        _ = try await analyzer.run()
        _ = try await analyzer.run(ids: [vault.id, notes.id])
        XCTAssertFalse(sent.value.contains { $0.contains("vault secret") })
        XCTAssertEqual(sent.value.count, 2)
        XCTAssertNil(store.analyses()[vault.id])
    }

    func testReplyArrivingAfterCancellationIsNotWritten() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        // A client that ignores cancellation and answers anyway.
        let analyzer = analyzer(texts: [row.id: "hello there"]) { _ in
            while !Task.isCancelled { await Task.yield() }
            return #"{"topic":"late"}"#
        }
        let task = Task { try await analyzer.run() }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let outcome = try await task.value
        XCTAssertTrue(outcome.cancelled)
        XCTAssertNil(store.analyses()[row.id])
    }

    func testUnusableEndpointThrowsBeforeAnyRequest() async {
        let analyzer = InsightsAnalyzer(
            store: store,
            llm: LLMConfig(baseURL: "http://192.168.1.20:11434/v1", model: "m", apiKeyEnvVar: nil),
            transcripts: { [:] }
        )
        do {
            _ = try await analyzer.run()
            XCTFail("expected cleartext remote endpoint to be refused")
        } catch {}
    }
}

final class InsightsConfigTests: XCTestCase {
    func testConfigWithoutInsightsDecodesToDefaults() throws {
        let json = #"{"schema_version":1,"model":"base.en","default_mode":"raw"}"#
        let config = try VoxJSON.decoder().decode(VoxConfig.self, from: Data(json.utf8))
        XCTAssertNil(config.insights)
        XCTAssertTrue(config.insightsSettings.isEnabled)
        XCTAssertFalse(config.insightsSettings.analysisEnabled)
        XCTAssertNil(config.insightsSettings.retentionDays)
        XCTAssertEqual(config.insightsSettings.comparisonTypingWPM, 40)
    }

    func testInsightsRoundTripsThroughJSON() throws {
        var config = VoxConfig()
        config.insights = InsightsConfig(
            llmAnalysis: true,
            analysisLLM: AnalysisLLMOverride(baseURL: "https://api.example.com/v1", model: "big", apiKeyEnvVar: "EXAMPLE_KEY"),
            excludedApps: [AppExclusion(bundleID: "com.example.vault", name: "Vault", excludeFromInsights: true, skipSessionHistory: true)],
            retentionDays: 90,
            typingWPM: 55
        )
        let data = try VoxJSON.encoder().encode(config)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"base_url\":\"https:\\/\\/api.example.com\\/v1\"") || text.contains("\"base_url\":\"https://api.example.com/v1\""))
        XCTAssertTrue(text.contains("\"bundle_id\""))
        XCTAssertEqual(try VoxJSON.decoder().decode(VoxConfig.self, from: data), config)
    }

    func testEffectiveLLMDefaultsToModesEndpointAndOverrideDropsKey() {
        let base = LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: "phi4-mini", apiKeyEnvVar: "LITELLM_API_KEY")
        XCTAssertEqual(InsightsConfig().effectiveLLM(base: base), base)

        let modelOnly = InsightsConfig(analysisLLM: AnalysisLLMOverride(model: "qwen3:14b")).effectiveLLM(base: base)
        XCTAssertEqual(modelOnly.baseURL, base.baseURL)
        XCTAssertEqual(modelOnly.model, "qwen3:14b")
        XCTAssertEqual(modelOnly.apiKeyEnvVar, "LITELLM_API_KEY")

        let remote = InsightsConfig(analysisLLM: AnalysisLLMOverride(baseURL: "https://api.example.com/v1")).effectiveLLM(base: base)
        XCTAssertNil(remote.apiKeyEnvVar)
        XCTAssertFalse(remote.isLoopbackEndpoint)
        XCTAssertEqual(remote.endpointHost, "api.example.com")
        XCTAssertTrue(base.isLoopbackEndpoint)
    }

    func testCleartextRemoteAnalysisOverrideFailsValidation() {
        var config = VoxConfig()
        config.insights = InsightsConfig(analysisLLM: AnalysisLLMOverride(baseURL: "http://10.0.0.2:11434/v1"))
        XCTAssertThrowsError(try config.validate())
        config.insights?.analysisLLM?.baseURL = "https://api.example.com/v1"
        XCTAssertNoThrow(try config.validate())
        config.insights?.analysisLLM?.baseURL = "http://localhost:11434/v1"
        XCTAssertNoThrow(try config.validate())
    }

    func testConfigKeysSetInsightsValues() throws {
        var config = VoxConfig()
        try ConfigKeys.set("insights.llm_analysis", to: "on", in: &config)
        try ConfigKeys.set("insights.retention_days", to: "90", in: &config)
        try ConfigKeys.set("insights.analysis_model", to: "qwen3:14b", in: &config)
        XCTAssertEqual(config.insights?.llmAnalysis, true)
        XCTAssertEqual(config.insights?.retentionDays, 90)
        XCTAssertEqual(config.insights?.analysisLLM?.model, "qwen3:14b")
        try ConfigKeys.set("insights.analysis_model", to: "default", in: &config)
        XCTAssertNil(config.insights?.analysisLLM)
        XCTAssertThrowsError(try ConfigKeys.set("insights.analysis_base_url", to: "http://10.0.0.2:11434/v1", in: &config))
        XCTAssertThrowsError(try ConfigKeys.set("insights.llm_schedule", to: "sometimes", in: &config))
    }

    func testInsightsSectionIsInActivityGroup() {
        XCTAssertEqual(VoxSection.insights.group, .activity)
        XCTAssertEqual(VoxSection.Group.activity.sections, [.history, .meetings, .insights])
    }
}
