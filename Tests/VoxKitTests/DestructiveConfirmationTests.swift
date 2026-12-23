import XCTest
@testable import VoxKit

final class DestructiveConfirmationTests: XCTestCase {
    func testClearHistorySaysWhatGoesAndWhatStays() {
        let c = DestructiveConfirmation.clearHistory(entries: 12, recordings: 3)
        XCTAssertEqual(c.title, "Clear all session history?")
        XCTAssertEqual(c.confirmTitle, "Clear History")
        for part in ["12 transcripts", "3 kept recordings", "word timing files", "set aside", "vocabulary rules are kept", "Insights stats", "can't be undone"] {
            XCTAssertTrue(c.message.contains(part), "missing “\(part)”: \(c.message)")
        }
        XCTAssertTrue(DestructiveConfirmation.clearHistory(entries: 1, recordings: 1).message.contains("1 transcript from"))
        XCTAssertEqual(DestructiveConfirmation.cancelTitle, "Cancel")
    }

    /// The alert names everything `SessionHistory.clear()`'s eraser deletes:
    /// a new `.historyCleared` target fails here until the wording covers it.
    func testClearHistoryNamesEveryErasedTarget() {
        let paths = VoxPaths(supportDirectory: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vox-confirm-\(UUID())"))
        let targets = PrivateDataEraser(paths: paths).targets(for: .historyCleared).map(\.url.lastPathComponent)
        XCTAssertFalse(targets.isEmpty)
        let message = DestructiveConfirmation.clearHistory(entries: 2, recordings: 1).message
        for target in targets {
            guard let phrase = DestructiveConfirmation.historyClearedTargets[target] else {
                XCTFail("PrivateDataEraser erases \(target) on Clear history; name it in DestructiveConfirmation.historyClearedTargets and the alert")
                continue
            }
            XCTAssertTrue(message.contains(phrase), "the Clear history alert doesn't mention \(phrase) (\(target))")
        }
        // Kept, by owner decision: the rules file isn't an erase target.
        XCTAssertFalse(targets.contains("rules.json"))
    }

    /// Every confirmation says it's permanent, has a destructive button
    /// title that isn't Cancel, and a title that asks.
    func testEveryConfirmationIsExplicit() {
        let all: [DestructiveConfirmation] = [
            .clearHistory(entries: 3, recordings: 0), .trimHistory(limit: 40, entries: 52),
            .deleteRecordings(count: 2, bytes: 10), .stopKeepingRecordings(count: 2, bytes: 10),
            .deleteInsightsData, .deleteSummaries, .deleteHistoryBackups, .forgetApp("Slack"), .forgetBefore("2026-01-01"),
            .deleteIdeals(count: 3),
            .deleteEvalResults(count: 3),
        ]
        for c in all {
            XCTAssertTrue(c.message.contains("can't be undone"), c.title)
            XCTAssertTrue(c.title.hasSuffix("?"), c.title)
            XCTAssertNotEqual(c.confirmTitle, DestructiveConfirmation.cancelTitle)
        }
        XCTAssertTrue(DestructiveConfirmation.trimHistory(limit: 40, entries: 52).message.contains("oldest 12 transcripts"))
        XCTAssertTrue(DestructiveConfirmation.trimHistory(limit: 40, entries: 41).message.contains("oldest 1 transcript,"))
    }

    func testDeleteRecordings() {
        let c = DestructiveConfirmation.deleteRecordings(count: 2, bytes: 4096)
        XCTAssertTrue(c.message.contains("2 kept recordings"))
        XCTAssertTrue(c.message.contains("can't be undone"))
        XCTAssertTrue(c.message.contains("Session history, its text and Insights are kept"))
    }

    func testCLIConfirmation() {
        var asked = 0
        func ask(_ answer: String?) -> () -> String? { { asked += 1; return answer } }
        XCTAssertEqual(CLIConfirmation.decide(yes: true, interactive: false, ask: ask("no")), .confirmed)
        XCTAssertEqual(asked, 0, "--yes never prompts")
        XCTAssertEqual(CLIConfirmation.decide(yes: false, interactive: false, ask: ask("yes")), .needsYes)
        XCTAssertEqual(asked, 0, "a script or pipe is never prompted")
        XCTAssertEqual(CLIConfirmation.decide(yes: false, interactive: true, ask: ask("yes")), .confirmed)
        XCTAssertEqual(CLIConfirmation.decide(yes: false, interactive: true, ask: ask(" Y \n")), .confirmed)
        XCTAssertTrue(CLIConfirmation.prompt.contains("yes (or y)"), "the prompt names both answers it accepts")
        // Return alone, anything else, or EOF cancels: the default is no.
        for answer in ["", "n", "no", "yess", nil] as [String?] {
            XCTAssertEqual(CLIConfirmation.decide(yes: false, interactive: true, ask: ask(answer)), .declined, "\(String(describing: answer))")
        }
    }

    func testDeletingEvaluationDataSaysWhatGoes() {
        let confirmation = DestructiveConfirmation.deleteEvaluationData(outputs: 3, picks: 1)
        XCTAssertTrue(confirmation.message.contains("3 scored outputs"))
        XCTAssertTrue(confirmation.message.contains("1 blind pick"))
        XCTAssertTrue(confirmation.message.contains("Ideal outputs and prompt versions are kept"))
        XCTAssertEqual(confirmation.confirmTitle, "Delete")
    }
}
