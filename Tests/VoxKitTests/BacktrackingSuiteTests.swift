import XCTest

@testable import VoxKit

final class BacktrackingSuiteTests: XCTestCase {
    func testSuiteShape() {
        let cases = BacktrackingSuite.cases
        XCTAssertGreaterThanOrEqual(cases.count, 40)
        XCTAssertEqual(Set(cases.map(\.id)).count, cases.count, "ids are unique")
        XCTAssertEqual(Set(cases.map(\.category)), Set(BacktrackingSuite.categories))
        for category in BacktrackingSuite.categories {
            XCTAssertGreaterThanOrEqual(cases.filter { $0.category == category }.count, 4, category)
        }
    }

    /// The ideal output passes its own checks…
    func testExpectedOutputsPass() {
        for testCase in BacktrackingSuite.cases {
            let score = BacktrackingSuite.score(testCase, output: testCase.expected)
            XCTAssertTrue(score.passed, "\(testCase.id): leftover \(score.leftover), missing \(score.missing)")
        }
    }

    /// …and the raw dictation, corrections and all, does not count as
    /// resolved (so the scorer would notice a mode that changes nothing).
    func testRawInputIsNotResolved() {
        let corrections = BacktrackingSuite.cases.filter(BacktrackingSuite.hasCorrection)
        XCTAssertGreaterThanOrEqual(corrections.count, 30)
        for testCase in corrections {
            XCTAssertNotEqual(testCase.category, "kept", testCase.id)
            XCTAssertFalse(BacktrackingSuite.score(testCase, output: testCase.input).resolved, testCase.id)
        }
        // With nothing to correct, returning the input unchanged passes.
        for testCase in BacktrackingSuite.cases where !BacktrackingSuite.hasCorrection(testCase) {
            XCTAssertTrue(BacktrackingSuite.score(testCase, output: testCase.input).passed, testCase.id)
        }
    }

    func testScorerCatchesOverDeletionAndAnswers() {
        let kept = BacktrackingSuite.cases.first { $0.id == "kept-3" }!
        let overDeleted = BacktrackingSuite.score(kept, output: "For the database, or maybe SQLite. We should compare both before deciding.")
        XCTAssertTrue(overDeleted.resolved)
        XCTAssertFalse(overDeleted.kept)
        XCTAssertEqual(overDeleted.missing, ["postgres is one option"])

        let question = BacktrackingSuite.cases.first { $0.id == "question-1" }!
        XCTAssertFalse(BacktrackingSuite.score(question, output: "Swift uses ARC, not a tracing collector.").passed)
    }

    /// The owner's guidance: rough edges are fine, intent matters.
    /// Leftover correction words and filler don't fail a case; a paraphrase
    /// or tightened rewrite does.
    func testRoughEdgesPassButParaphraseFails() {
        let launch = BacktrackingSuite.cases.first { $0.id == "abandoned-4" }!
        XCTAssertTrue(BacktrackingSuite.score(launch, output: "No forget it, they're swamped, I'll just read the terms myself tonight.").passed)
        XCTAssertFalse(BacktrackingSuite.score(launch, output: "I'll review the terms tonight.").kept)

        let coding = BacktrackingSuite.cases.first { $0.id == "coding-1" }!
        XCTAssertTrue(BacktrackingSuite.score(coding, output: "Git checkout, sorry, the release branch, then pull and rebuild the Docker image.").passed)

        let meeting = BacktrackingSuite.cases.first { $0.id == "kept-2" }!
        XCTAssertFalse(BacktrackingSuite.score(meeting, output: "Meeting went well; demo liked; pricing concern for next week.").kept)
    }

    func testNormalizationMatchesNumbersAndLists() {
        XCTAssertEqual(BacktrackingSuite.normalize("$5,400 at 6:30, 1. Milk!"), " 5400 at 6:30 1 milk ")
        XCTAssertEqual(BacktrackingSuite.normalize("At 9:00 PM, room 4:005"), " at 9 pm room 4:005 ")
        let rent = BacktrackingSuite.cases.first { $0.id == "numbers-1" }!
        XCTAssertTrue(BacktrackingSuite.score(rent, output: "Tell the landlord the rent is 1,950 dollars a month from the second of May.").passed)
        XCTAssertFalse(BacktrackingSuite.score(rent, output: "The rent is $1,850 a month from May 2nd.").resolved)
    }

    func testSmoothShipsTheSixDiverseExamples() {
        let examples = ModeDefinition.smooth.examples ?? []
        XCTAssertEqual(examples.count, 6)
        XCTAssertEqual(examples.last?.input, examples.last?.output, "the already-clean example is unchanged")
        // No suite case is also a few-shot example (that would be teaching to the test).
        let inputs = Set(examples.map(\.input))
        XCTAssertTrue(BacktrackingSuite.cases.allSatisfy { !inputs.contains($0.input) })
    }
}
