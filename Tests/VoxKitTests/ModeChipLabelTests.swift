import XCTest
@testable import VoxKit

final class ModeChipLabelTests: XCTestCase {
    func testOneTimePickNeverDropsNextOnly() {
        let labels = ModeChipLabel.candidates(appName: "Slack", mode: "email", picked: true)
        XCTAssertEqual(labels.first, "Slack · email · next only")
        XCTAssertTrue(labels.allSatisfy { $0.contains("next only") }, "\(labels)")
    }

    func testWithoutAPick() {
        XCTAssertEqual(ModeChipLabel.candidates(appName: "Slack", mode: "smooth", picked: false), ["Slack · smooth", "smooth"])
        XCTAssertEqual(ModeChipLabel.candidates(appName: nil, mode: "raw", picked: false).first, "Mode · raw")
        XCTAssertFalse(ModeChipLabel.candidates(appName: nil, mode: "raw", picked: false).contains { $0.contains("next only") })
    }

    /// Longest first, so the popover's ViewThatFits tries the full label first.
    func testLongestFirst() {
        for picked in [true, false] {
            let counts = ModeChipLabel.candidates(appName: "Terminal", mode: "cleanup", picked: picked).map(\.count)
            XCTAssertEqual(counts, counts.sorted(by: >))
        }
    }
}
