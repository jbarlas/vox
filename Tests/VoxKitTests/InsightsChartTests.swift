import XCTest

@testable import VoxKit

final class InsightsChartTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private let now = ISO8601DateFormatter().date(from: "2026-12-21T15:00:00Z")!

    private func row(daysAgo: Double, hour: Double = 0, words: Int = 60, seconds: Double = 30, app: AppRef? = nil,
                     source: InsightsSource = .hotkey) -> InsightsRow {
        InsightsRow(
            startedAt: now.addingTimeInterval(-daysAgo * 86_400 - hour * 3600),
            audioMs: Int(seconds * 1000), stopReason: .manual, words: words, rawWords: words,
            app: app, source: source
        )
    }

    func testChartFollowsTheSelectedRange() {
        let rows = (0..<60).map { row(daysAgo: Double($0)) }
        let week = InsightsAggregator.wpmSeries(rows, range: .week, now: now, calendar: calendar)
        XCTAssertEqual(week.bucket, .day)
        XCTAssertEqual(week.points.count, 7)
        XCTAssertEqual(week.start, calendar.date(from: DateComponents(year: 2026, month: 12, day: 15)))
        XCTAssertTrue(week.caption.contains("7 days"))

        let month = InsightsAggregator.wpmSeries(rows, range: .month, now: now, calendar: calendar)
        XCTAssertEqual(month.points.count, 30)

        let all = InsightsAggregator.wpmSeries(rows, range: .all, now: now, calendar: calendar)
        XCTAssertEqual(all.bucket, .day)
        XCTAssertEqual(all.points.count, 60)
        XCTAssertEqual(all.average ?? 0, 120, accuracy: 0.01)
    }

    func testTodayPlotsEachDictationAndAllTimeGoesWeeklyWhenLong() {
        let today = InsightsAggregator.wpmSeries(
            [row(daysAgo: 0, hour: 1), row(daysAgo: 0, hour: 3), row(daysAgo: 1)],
            range: .today, now: now, calendar: calendar
        )
        XCTAssertEqual(today.bucket, .session)
        XCTAssertEqual(today.points.count, 2)
        XCTAssertLessThanOrEqual(today.start, today.points[0].date)

        let long = (0..<200).map { row(daysAgo: Double($0)) }
        let all = InsightsAggregator.wpmSeries(long, range: .all, now: now, calendar: calendar)
        XCTAssertEqual(all.bucket, .week)
        XCTAssertLessThan(all.points.count, 32)
    }

    func testEmptyDaysBreakTheLine() {
        // Dictations 6, 5, 4 and 1 days ago: days 3 and 2 are empty.
        let rows = [6.0, 5, 4, 1].map { row(daysAgo: $0) }
        let week = InsightsAggregator.wpmSeries(rows, range: .week, now: now, calendar: calendar)
        XCTAssertEqual(week.points.map(\.segment), [0, 0, 0, 1])

        // Weeks: two consecutive, a missing one, then another.
        let weekly = InsightsAggregator.wpmSeries(
            [200.0, 193, 179, 100, 1].map { row(daysAgo: $0) }, range: .all, now: now, calendar: calendar
        )
        XCTAssertEqual(weekly.bucket, .week)
        XCTAssertEqual(Set(weekly.points.map(\.segment)).count, weekly.points.count - 1)
    }

    func testDailyTicksAreWholeDaysApart() {
        for range in [InsightsRange.week, .month] {
            let series = InsightsAggregator.wpmSeries([row(daysAgo: 0)], range: range, now: now, calendar: calendar)
            let ticks = series.axisTicks(count: 4, calendar: calendar)
            let gaps = zip(ticks, ticks.dropFirst()).map { calendar.dateComponents([.day], from: $0, to: $1).day! }
            XCTAssertGreaterThanOrEqual(ticks.count, 3, "\(range)")
            XCTAssertEqual(Set(gaps).count, 1, "\(range): \(gaps)")
        }
    }

    func testAxisTicksStayClearOfTheTrailingEdge() {
        let series = InsightsAggregator.wpmSeries((0..<30).map { row(daysAgo: Double($0)) }, range: .month, now: now, calendar: calendar)
        let ticks = series.axisTicks(count: 4, calendar: calendar)
        XCTAssertTrue((3...4).contains(ticks.count), "\(ticks.count) ticks")
        let span = series.end.timeIntervalSince(series.start)
        for tick in ticks {
            XCTAssertLessThanOrEqual(tick.timeIntervalSince(series.start), span * 0.85)
        }
    }

    func testAppCoverageTellsBackfilledFromPopoverSessions() {
        let backfilled = InsightsAppCoverage([row(daysAgo: 1, source: .backfill), row(daysAgo: 2, source: .backfill)])
        XCTAssertTrue(backfilled.onlyPredatesTracking)

        let mixed = InsightsAppCoverage([
            row(daysAgo: 1, source: .backfill),
            row(daysAgo: 0, source: .popover),
            row(daysAgo: 0, app: AppRef(bundleID: "com.apple.Notes", name: "Notes")),
        ])
        XCTAssertFalse(mixed.onlyPredatesTracking)
        XCTAssertEqual(mixed.withApp, 1)
        XCTAssertEqual(mixed.backfilled, 1)
        XCTAssertEqual(mixed.otherwise, 1)
    }

    /// A hotkey dictation's app reaches the stats row (the owner saw "No app
    /// recorded" only because every row was backfilled).
    func testRecorderKeepsTheFrontmostAppForHotkeyDictations() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = InsightsStore(paths: VoxPaths(supportDirectory: home))
        let recorder = InsightsRecorder(store: store, config: VoxConfig())
        let result = RecordResult(
            transcript: "Hello there friend.", rawTranscript: "Hello there friend.", mode: "raw", modeKind: .raw,
            model: "base.en", language: "en", durationMs: 4000, audioDurationMs: 4000, stopReason: .manual,
            startedAt: now, finishedAt: now.addingTimeInterval(4), timings: RecordTimings()
        )
        let app = AppRef(bundleID: "com.tinyspeck.slackmacgap", name: "Slack")
        _ = recorder.record(result: result, id: UUID(), app: app, source: .hotkey)
        XCTAssertEqual(store.rows().first?.app, app)
        XCTAssertEqual(store.rows().first?.source, InsightsSource.hotkey)
    }
}
