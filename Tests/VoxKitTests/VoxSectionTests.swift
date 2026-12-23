import XCTest

@testable import VoxKit

final class VoxSectionTests: XCTestCase {
    func testEverySectionBelongsToExactlyOneGroupInSidebarOrder() {
        let flattened = VoxSection.Group.allCases.flatMap(\.sections)
        XCTAssertEqual(flattened, VoxSection.allCases)
        XCTAssertEqual(Set(flattened).count, VoxSection.allCases.count)
    }

    func testNoGroupIsEmpty() {
        for group in VoxSection.Group.allCases {
            XCTAssertFalse(group.sections.isEmpty, "\(group) has no sections")
        }
    }

    func testTitlesAndSymbolsAreUniqueAndNonEmpty() {
        let titles = VoxSection.allCases.map(\.title)
        let symbols = VoxSection.allCases.map(\.systemImage)
        XCTAssertEqual(Set(titles).count, titles.count)
        XCTAssertEqual(Set(symbols).count, symbols.count)
        XCTAssertFalse(titles.contains(where: \.isEmpty))
        XCTAssertFalse(symbols.contains(where: \.isEmpty))
        XCTAssertFalse(VoxSection.Group.allCases.map(\.title).contains(where: \.isEmpty))
    }

    func testRawValuesRoundTripAndResolveFallsBack() {
        for section in VoxSection.allCases {
            XCTAssertEqual(VoxSection.resolve(section.rawValue), section)
        }
        XCTAssertEqual(VoxSection.resolve(nil), .initial)
        XCTAssertEqual(VoxSection.resolve("does-not-exist"), .initial)
    }

    func testHistoryOpensFirst() {
        XCTAssertEqual(VoxSection.initial, .history)
        XCTAssertEqual(VoxSection.allCases.first, .history)
    }

    func testGroupsMatchTheSidebar() {
        XCTAssertEqual(VoxSection.Group.allCases.map(\.title), ["Activity", "Writing", "Settings"])
        XCTAssertEqual(VoxSection.Group.activity.sections, [.history, .meetings, .insights])
        XCTAssertEqual(VoxSection.Group.writing.sections, [.vocabulary, .modes, .appModes, .snippets])
        XCTAssertEqual(VoxSection.Group.settings.sections, [.general, .llm, .evaluation, .output, .privacy])
        XCTAssertEqual(VoxSection.snippets.badge, "Soon")
        XCTAssertNil(VoxSection.appModes.badge)
        XCTAssertEqual(VoxSection.allCases.filter { $0.badge != nil }, [.snippets])
    }

    /// The old Settings window persisted its own identifiers; each one that
    /// no longer exists opens where its controls moved.
    func testLegacySettingsIdentifiersResolve() {
        XCTAssertEqual(VoxSection.resolve("general"), .general)
        XCTAssertEqual(VoxSection.resolve("feedback"), .general)
        XCTAssertEqual(VoxSection.resolve("appModes"), .appModes)
        XCTAssertEqual(VoxSection.resolve("app-modes"), .appModes)
        XCTAssertEqual(VoxSection.resolve("insights"), .insights)
        XCTAssertEqual(VoxSection.resolve("output"), .output)
    }
}
