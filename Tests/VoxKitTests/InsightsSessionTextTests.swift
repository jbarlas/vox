import XCTest

@testable import VoxKit

/// Recent sessions' text, from session history: the Pasted text | Original
/// transcript switch, Copy, search and the "Text not kept" state.
/// Synthetic text only.
final class InsightsSessionTextTests: XCTestCase {
    private func entry(
        id: UUID = UUID(), transcript: String, raw: String?, mode: String = "smooth", success: Bool? = true,
        error: String? = nil
    ) -> SessionEntry {
        SessionEntry(
            id: id, transcript: transcript, rawTranscript: raw, mode: mode, model: "base.en",
            success: success, errorCode: error == nil ? nil : .llm, errorMessage: error
        )
    }

    func testSwitchShowsOnlyWhenTheOriginalDiffers() {
        let smoothed = InsightsSessionText(entry: entry(
            transcript: "Ship it tomorrow at 9.", raw: "ship it tonight sorry tomorrow at nine"
        ))!
        XCTAssertTrue(smoothed.showsSwitch)
        XCTAssertEqual(smoothed.original, "ship it tonight sorry tomorrow at nine")

        // Raw mode: the same text, give or take surrounding whitespace.
        let raw = InsightsSessionText(entry: entry(transcript: "ship it tomorrow", raw: " ship it tomorrow\n", mode: "raw"))!
        XCTAssertFalse(raw.showsSwitch)
        XCTAssertNil(raw.original)

        // Logged before the raw text was kept, or kept empty.
        XCTAssertFalse(InsightsSessionText(entry: entry(transcript: "Hello.", raw: nil))!.showsSwitch)
        XCTAssertFalse(InsightsSessionText(entry: entry(transcript: "Hello.", raw: "   "))!.showsSwitch)
    }

    func testFailedModeDeliversTheOriginalWithoutASwitch() {
        let failed = InsightsSessionText(entry: entry(
            transcript: "compare the two models", raw: "compare the two models", success: false,
            error: "Mode 'smooth' failed: the LLM endpoint wasn't reachable"
        ))!
        XCTAssertFalse(failed.showsSwitch)
        XCTAssertEqual(failed.modeFailure, "Mode 'smooth' failed: the LLM endpoint wasn't reachable")
        XCTAssertEqual(failed.text(for: .pasted), "compare the two models")
    }

    func testNoTextWhenTheDictationProducedNone() {
        XCTAssertNil(InsightsSessionText(entry: entry(transcript: "", raw: nil, success: false, error: "No speech")))
        XCTAssertNil(InsightsSessionText(entry: entry(transcript: "  \n", raw: "")))
    }

    func testCopyTakesTheShownTab() {
        let text = InsightsSessionText(pasted: "Ship it tomorrow.", original: "ship it uh tomorrow")
        XCTAssertEqual(text.text(for: .pasted), "Ship it tomorrow.")
        XCTAssertEqual(text.text(for: .original), "ship it uh tomorrow")
        // No separate original: the original tab can't copy something else.
        let single = InsightsSessionText(pasted: "Ship it tomorrow.", original: "Ship it tomorrow.")
        XCTAssertEqual(single.text(for: .original), "Ship it tomorrow.")
    }

    func testSearchCoversPastedAndOriginalText() {
        let now = Date()
        let rows = (0..<4).map { InsightsRow(startedAt: now.addingTimeInterval(Double(-$0) * 60), words: 10, mode: "smooth") }
        let entries = [
            entry(id: rows[0].id, transcript: "Rebase the feature branch onto main.", raw: "rebase the feature branch onto main"),
            entry(id: rows[1].id, transcript: "The boiler service is on the 10th.", raw: "the boiler service is on the ninth no the tenth"),
            entry(id: rows[2].id, transcript: "Dinner Friday at 7?", raw: "dinner friday at seven"),
        ]
        let history = InsightsSessionText.Index(entries)
        func ids(_ query: String) -> [UUID] {
            InsightsAggregator.recent(rows, analyses: [:], matching: query, history: history).map(\.id)
        }
        XCTAssertEqual(ids("branch"), [rows[0].id])
        XCTAssertEqual(ids("BOILER"), [rows[1].id], "case-insensitive")
        XCTAssertEqual(ids("ninth"), [rows[1].id], "matches the original transcript too")
        XCTAssertEqual(ids("seven"), [rows[2].id])
        XCTAssertEqual(ids("nothing like this"), [])
        XCTAssertEqual(ids("").count, 4)
    }

    func testTextNotKeptSaysWhy() {
        let now = Date()
        let skipped = InsightsRow(
            startedAt: now, words: 10, app: AppRef(bundleID: "com.example.chat", name: "Chat")
        )
        let trimmed = InsightsRow(startedAt: now.addingTimeInterval(-60), words: 10)
        let failed = InsightsRow(startedAt: now.addingTimeInterval(-120), words: 0)
        let kept = InsightsRow(startedAt: now.addingTimeInterval(-180), words: 5)
        let history = InsightsSessionText.Index([
            entry(id: failed.id, transcript: "", raw: nil, success: false, error: "No speech"),
            entry(id: kept.id, transcript: "Hello there.", raw: "hello there"),
        ])
        var config = InsightsConfig.default
        config.excludedApps = [AppExclusion(bundleID: "com.example.chat", name: "Chat", excludeFromInsights: false, skipSessionHistory: true)]

        let items = Dictionary(uniqueKeysWithValues: InsightsAggregator.recent(
            [skipped, trimmed, failed, kept], analyses: [:], history: history, config: config
        ).map { ($0.id, $0) })
        XCTAssertEqual(items[skipped.id]?.textMissing, .appSkipsHistory(appName: "Chat"))
        XCTAssertEqual(items[trimmed.id]?.textMissing, .notInHistory)
        XCTAssertEqual(items[failed.id]?.textMissing, .noText)
        XCTAssertNil(items[kept.id]?.textMissing)
        XCTAssertEqual(items[kept.id]?.text?.pasted, "Hello there.")
        XCTAssertTrue(InsightsTextMissing.appSkipsHistory(appName: "Chat").message.contains("Don't keep in session history"))

        // Before session history is read, nothing is reported missing.
        XCTAssertNil(InsightsAggregator.recent([trimmed], analyses: [:]).first?.textMissing)
    }

    /// Records written by the old ✓/✗ spot-check still decode.
    func testOldSpotCheckMarksStillDecode() throws {
        let id = UUID()
        let line = """
            {"id":"\(id.uuidString)","status":"analyzed","topic":"git rebase","summary":"Rebases.","topic_verdict":true,\
            "summary_verdict":false,"category":"Coding & tools","category_source":"llm","category_verdict":true,\
            "category_judged":"Coding & tools","attempts":1,"v":1}
            """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(AnalysisRecord.self, from: Data(line.utf8))
        XCTAssertEqual(record.topicVerdict, true)
        XCTAssertEqual(record.summaryVerdict, false)
        let row = InsightsRow(id: id, startedAt: Date(), words: 10)
        let status = InsightsAggregator.analysisStatus([row], analyses: [id: record])
        XCTAssertEqual(status.analyzed, 1)
        XCTAssertEqual(status.categoryMoved, 0)
        XCTAssertEqual(status.modelCategorized, 1)
    }
}
