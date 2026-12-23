import XCTest
@testable import VoxKit

final class DestructiveConfirmationTests: XCTestCase {
    func testClearHistorySaysWhatGoesAndWhatStays() {
        let c = DestructiveConfirmation.clearHistory(entries: 12, recordings: 3)
        XCTAssertEqual(c.title, "Clear all session history?")
        XCTAssertEqual(c.confirmTitle, "Clear History")
        for part in ["12 transcripts", "3 kept recordings", "word timing files", "set aside", "vocabulary and its rules are kept", "can't be undone"] {
            XCTAssertTrue(c.message.contains(part), "missing “\(part)”: \(c.message)")
        }
        XCTAssertTrue(DestructiveConfirmation.clearHistory(entries: 1, recordings: 1).message.contains("1 transcript from"))
        XCTAssertEqual(DestructiveConfirmation.cancelTitle, "Cancel")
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
        // Return alone, anything else, or EOF cancels: the default is no.
        for answer in ["", "n", "no", "yess", nil] as [String?] {
            XCTAssertEqual(CLIConfirmation.decide(yes: false, interactive: true, ask: ask(answer)), .declined, "\(String(describing: answer))")
        }
    }
}
