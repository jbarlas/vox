import XCTest

@testable import VoxKit

final class CommonSpeechTests: XCTestCase {
    func testDesignExamples() {
        // §5.4 and the §5.9 walkthrough.
        XCTAssertTrue(CommonSpeech.isOrdinary("light switch"))
        XCTAssertTrue(CommonSpeech.isOrdinary("tide water"))
        XCTAssertTrue(CommonSpeech.isOrdinary("cube control"))
        XCTAssertFalse(CommonSpeech.isOrdinary("Zefferin"))
    }

    func testEveryWordMustBeOrdinary() {
        XCTAssertFalse(CommonSpeech.isOrdinary("ask Zefferin"))
        XCTAssertFalse(CommonSpeech.isOrdinary("Zefferin light"))
    }

    func testCaseAndPunctuationAreIgnored() {
        XCTAssertTrue(CommonSpeech.isOrdinary("Light Switch,"))
        XCTAssertFalse(CommonSpeech.isOrdinary("Zefferin's"))
        XCTAssertFalse(CommonSpeech.isOrdinary("ZEFFERIN."))
    }

    func testInflectionsCountThroughTheirHeadword() {
        XCTAssertTrue(CommonSpeech.isOrdinary("switches"))
        XCTAssertTrue(CommonSpeech.isOrdinary("don't"))
        XCTAssertTrue(CommonSpeech.isOrdinary("the controller's"))
    }

    func testNumbersAndEmptyAreOrdinary() {
        // Safe by default: ordinary means Hint only.
        XCTAssertTrue(CommonSpeech.isOrdinary("42"))
        XCTAssertTrue(CommonSpeech.isOrdinary(""))
    }

    func testOrdinaryMeansTopTwentyThousand() {
        XCTAssertEqual(CommonSpeech.ordinaryWords.count, CommonSpeech.ordinaryRank)
        XCTAssertEqual(CommonSpeech.ordinaryRank, 20_000)
        // Ranked about 4,600 and 11,500 in the 50,000-word table.
        XCTAssertTrue(CommonSpeech.ordinaryWords.contains("tide"))
        XCTAssertTrue(CommonSpeech.ordinaryWords.contains("cube"))
        // Ranked about 23,800: in the table, but not ordinary.
        XCTAssertFalse(CommonSpeech.ordinaryWords.contains("republicanism"))
        XCTAssertNotNil(ReferenceWordFrequencies.shares["republicanism"])
        XCTAssertFalse(CommonSpeech.isOrdinary("republicanism"))
    }
}
