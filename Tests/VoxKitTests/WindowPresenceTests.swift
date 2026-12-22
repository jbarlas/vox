import XCTest

@testable import VoxKit

final class WindowPresenceTests: XCTestCase {
    let own: Int32 = 100
    let finder: Int32 = 200
    let mail: Int32 = 300

    func testStartsMenuBarOnly() {
        let presence = WindowPresence()
        XCTAssertEqual(presence.policy, .accessory)
        XCTAssertTrue(presence.openWindows.isEmpty)
    }

    func testOpeningBecomesRegularThenActivates() {
        var presence = WindowPresence()
        XCTAssertEqual(presence.show("main", frontmost: finder, ownPID: own), [.setPolicy(.regular), .activateSelf])
        XCTAssertEqual(presence.policy, .regular)
        XCTAssertEqual(presence.returnTo, finder)
    }

    func testReopeningAnOpenWindowOnlyActivates() {
        var presence = WindowPresence()
        _ = presence.show("main", frontmost: finder, ownPID: own)
        XCTAssertEqual(presence.show("main", frontmost: own, ownPID: own), [.activateSelf])
        // Vox itself in front doesn't replace where focus goes back to.
        XCTAssertEqual(presence.returnTo, finder)
    }

    func testClosingTheLastWindowGoesBackToMenuBarAndReturnsFocus() {
        var presence = WindowPresence()
        _ = presence.show("main", frontmost: mail, ownPID: own)
        XCTAssertEqual(
            presence.closed("main", isActive: true),
            [.closeAuxiliaryWindows, .setPolicy(.accessory), .activate(pid: mail)]
        )
        XCTAssertEqual(presence.policy, .accessory)
        XCTAssertNil(presence.returnTo)
    }

    func testClosingWhileAnotherAppIsActiveLeavesFocusAlone() {
        var presence = WindowPresence()
        _ = presence.show("main", frontmost: mail, ownPID: own)
        XCTAssertEqual(presence.closed("main", isActive: false), [.closeAuxiliaryWindows, .setPolicy(.accessory)])
    }

    func testNoFocusHandBackWhenOpenedFromVoxItself() {
        var presence = WindowPresence()
        _ = presence.show("main", frontmost: own, ownPID: own)
        XCTAssertEqual(presence.closed("main", isActive: true), [.closeAuxiliaryWindows, .setPolicy(.accessory)])
    }

    func testStaysRegularUntilEveryWindowCloses() {
        var presence = WindowPresence()
        _ = presence.show("main", frontmost: finder, ownPID: own)
        XCTAssertEqual(presence.show("sheet", frontmost: own, ownPID: own), [.activateSelf])
        XCTAssertEqual(presence.closed("main", isActive: true), [])
        XCTAssertEqual(presence.policy, .regular)
        XCTAssertEqual(presence.closed("sheet", isActive: true).first, .closeAuxiliaryWindows)
        XCTAssertEqual(presence.policy, .accessory)
    }

    func testClosingAnUnknownOrAlreadyClosedWindowDoesNothing() {
        var presence = WindowPresence()
        XCTAssertEqual(presence.closed("main", isActive: true), [])
        _ = presence.show("main", frontmost: finder, ownPID: own)
        _ = presence.closed("main", isActive: true)
        XCTAssertEqual(presence.closed("main", isActive: true), [])
        XCTAssertEqual(presence.policy, .accessory)
    }

    func testOpenCloseOpenCycles() {
        var presence = WindowPresence()
        for frontmost in [finder, mail, finder] {
            XCTAssertEqual(presence.show("main", frontmost: frontmost, ownPID: own), [.setPolicy(.regular), .activateSelf])
            XCTAssertEqual(presence.closed("main", isActive: true).last, .activate(pid: frontmost))
        }
    }
}
