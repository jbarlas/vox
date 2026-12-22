import XCTest

@testable import VoxKit

final class WindowPresenceTests: XCTestCase {
    func testStartsMenuBarOnly() {
        let presence = WindowPresence()
        XCTAssertEqual(presence.policy, .accessory)
        XCTAssertTrue(presence.openWindows.isEmpty)
    }

    func testOpeningBecomesRegularThenActivates() {
        var presence = WindowPresence()
        XCTAssertEqual(presence.show("main"), [.setPolicy(.regular), .activateSelf])
        XCTAssertEqual(presence.policy, .regular)
    }

    func testReopeningAnOpenWindowOnlyActivates() {
        var presence = WindowPresence()
        _ = presence.show("main")
        XCTAssertEqual(presence.show("main"), [.activateSelf])
    }

    func testClosingTheLastWindowWhileActiveYieldsToTheSystem() {
        var presence = WindowPresence()
        _ = presence.show("main")
        XCTAssertEqual(
            presence.closed("main", isActive: true),
            [.closeAuxiliaryWindows, .setPolicy(.accessory), .yieldActivation]
        )
        XCTAssertEqual(presence.policy, .accessory)
    }

    /// Opened from Safari, Cmd-Tab to Terminal and back, Cmd-W: the closing
    /// rule doesn't know or care where the window was opened from, so it
    /// can't raise Safari over Terminal. Same when the window was opened
    /// while Vox itself was in front, or the app it came from has quit:
    /// nothing is remembered, so nothing stale is activated, and Vox still
    /// stops being active.
    func testClosingNeverActivatesAnAppRememberedFromOpening() {
        for _ in 0..<3 {
            var presence = WindowPresence()
            _ = presence.show("main")
            _ = presence.show("main")  // switched back via Cmd-Tab / Dock
            let actions = presence.closed("main", isActive: true)
            XCTAssertEqual(actions.last, .yieldActivation)
            XCTAssertFalse(actions.contains(.activateSelf))
        }
    }

    func testClosingWhileAnotherAppIsActiveLeavesFocusAlone() {
        var presence = WindowPresence()
        _ = presence.show("main")
        XCTAssertEqual(presence.closed("main", isActive: false), [.closeAuxiliaryWindows, .setPolicy(.accessory)])
    }

    func testStaysRegularUntilEveryWindowCloses() {
        var presence = WindowPresence()
        _ = presence.show("main")
        XCTAssertEqual(presence.show("sheet"), [.activateSelf])
        XCTAssertEqual(presence.closed("main", isActive: true), [])
        XCTAssertEqual(presence.policy, .regular)
        XCTAssertEqual(presence.closed("sheet", isActive: true), [.closeAuxiliaryWindows, .setPolicy(.accessory), .yieldActivation])
        XCTAssertEqual(presence.policy, .accessory)
    }

    func testClosingAnUnknownOrAlreadyClosedWindowDoesNothing() {
        var presence = WindowPresence()
        XCTAssertEqual(presence.closed("main", isActive: true), [])
        _ = presence.show("main")
        _ = presence.closed("main", isActive: true)
        XCTAssertEqual(presence.closed("main", isActive: true), [])
        XCTAssertEqual(presence.policy, .accessory)
    }

    func testOpenCloseOpenCycles() {
        var presence = WindowPresence()
        for _ in 0..<3 {
            XCTAssertEqual(presence.show("main"), [.setPolicy(.regular), .activateSelf])
            XCTAssertEqual(presence.closed("main", isActive: true).last, .yieldActivation)
        }
    }
}
