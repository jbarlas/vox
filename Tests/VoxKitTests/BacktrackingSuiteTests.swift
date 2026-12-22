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
        XCTAssertEqual(BacktrackingSuite.normalize("$5,400 at 6:30, 1. Milk!"), " 5400 at 6 30 1 milk ")
        XCTAssertEqual(BacktrackingSuite.normalize("At 9:00 PM, room 405"), " at 9 pm room 405 ")
        let rent = BacktrackingSuite.cases.first { $0.id == "numbers-1" }!
        XCTAssertTrue(BacktrackingSuite.score(rent, output: "Tell the landlord the rent is 1,950 dollars a month from the second of May.").passed)
        XCTAssertFalse(BacktrackingSuite.score(rent, output: "The rent is $1,850 a month from May 2nd.").resolved)
    }

    /// Formatting is never scored: digits, number words, ordinals, "k",
    /// times and day/month order all read the same.
    func testNumberAndDateFormatsReadTheSame() {
        let same: [(String, String)] = [
            ("$5,400", "fifty four hundred dollars"),
            ("room 405", "room four oh five"),
            ("at 3:30", "at three thirty"),
            ("on June 3rd", "on the third of June"),
            ("March 15th", "the fifteenth of March"),
            ("8k", "eight thousand"),
            ("$8,000", "8 thousand"),
            ("25 chairs", "twenty five chairs"),
            ("at 4", "at four"),
            ("version 3", "version three"),
            ("12:15", "twelve fifteen"),
        ]
        for (digits, words) in same {
            let a = BacktrackingSuite.normalize(digits).replacingOccurrences(of: " the ", with: " ")
            let b = BacktrackingSuite.normalize(words).replacingOccurrences(of: " the ", with: " ")
            XCTAssertTrue(a.contains(b.trimmingCharacters(in: .whitespaces)) || b.contains(a.trimmingCharacters(in: .whitespaces)), "\(digits) vs \(words): \(a) / \(b)")
        }
        // The review's examples: right content in another format keeps it.
        let outputs = [
            "numbers-4": "The meeting is at three thirty in room four oh five.",
            "numbers-5": "Order twenty five chairs for the event on the third of June.",
            "multiple-4": "The deadline is the 15th of March, and the budget is eight thousand.",
            "message-1": "Text Maria that I'll be late, more like thirty minutes, and ask her to start without me.",
        ]
        for (id, output) in outputs {
            let testCase = BacktrackingSuite.cases.first { $0.id == id }!
            let score = BacktrackingSuite.score(testCase, output: output)
            XCTAssertTrue(score.passed, "\(id): missing \(score.missing), leftover \(score.leftover)")
        }
    }

    /// The expected output written the way it was spoken (number words,
    /// no punctuation) still keeps its content.
    func testSpokenFormOfExpectedStillKept() {
        let spoken: [String: String] = [
            "numbers-1": "tell the landlord the rent is nineteen fifty a month starting on the second of may",
            "numbers-2": "schedule the dentist for thursday the tenth at four",
            "numbers-3": "put the budget at ten thousand and well revisit in march",
            "numbers-4": "the meeting is at three thirty in room four oh five",
            "numbers-5": "order twenty five chairs for the event on june third",
            "multiple-1": "book the flight for the fourteenth from providence and a window seat",
            "multiple-2": "call it version three and ship it thursday before the holiday",
            "multiple-4": "the deadline is march fifteenth and the budget is eight k",
            "coding-4": "set the timeout to sixty seconds in config dot json under the llm section",
            "message-2": "dear mr patel we are happy to offer a three year term at the same rate following up on the lease renewal",
            "message-3": "hi team the release is tomorrow night at nine please dont merge anything after six",
        ]
        for (id, text) in spoken {
            let testCase = BacktrackingSuite.cases.first { $0.id == id }!
            let score = BacktrackingSuite.score(testCase, output: text)
            XCTAssertTrue(score.kept, "\(id): missing \(score.missing)")
            XCTAssertTrue(score.resolved, "\(id): leftover \(score.leftover)")
        }
    }

    /// Both versions left in, with only the correction words removed, must
    /// not count as resolved.
    func testBothVersionsWithoutCorrectionWordsAreNotResolved() {
        let markers = [
            "no wait", "scratch that", "never mind", "let me rephrase", "hold on", "make that", "forget it",
            "sorry", "actually", "i mean", "wait", "hmm", "no", "oh", "or",
        ]
        for testCase in BacktrackingSuite.cases where BacktrackingSuite.hasCorrection(testCase) {
            var text = BacktrackingSuite.normalize(testCase.input)
            for marker in markers { text = text.replacingOccurrences(of: " \(marker) ", with: " ") }
            XCTAssertFalse(BacktrackingSuite.score(testCase, output: text).resolved, "\(testCase.id): \(text)")
        }
        // The review's examples.
        let outputs = [
            "multiple-4": "The deadline is March 15th, and the budget is $5,000, $8,000.",
            "numbers-3": "Put the budget at 12k, 10k, and we'll revisit in March.",
            "coding-3": "Run the migration against staging, against the local database first, then staging tomorrow.",
            "coding-5": "Open the file src/app.swift, AppState.swift, and look at the save function.",
            "list-1": "Steps for the release: bump the version, update the changelog, tag it, run the full test suite, and tag it.",
        ]
        for (id, output) in outputs {
            let testCase = BacktrackingSuite.cases.first { $0.id == id }!
            XCTAssertFalse(BacktrackingSuite.score(testCase, output: output).resolved, id)
        }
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
