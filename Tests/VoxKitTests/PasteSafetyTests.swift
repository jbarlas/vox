import XCTest

@testable import VoxKit

final class PasteSafetyTests: XCTestCase {
    func testTerminalPasteDropsTrailingNewlines() {
        let multi = "git status\ngit log --oneline\n\n"
        XCTAssertEqual(TerminalPasteSafety.prepare(multi, forBundleID: "com.apple.Terminal"), "git status\ngit log --oneline")
        XCTAssertEqual(TerminalPasteSafety.prepare("ls -la \n", forBundleID: "com.googlecode.iterm2"), "ls -la")
        XCTAssertEqual(TerminalPasteSafety.prepare("Hello.\n", forBundleID: "com.apple.TextEdit"), "Hello.\n", "only terminals")
        XCTAssertEqual(TerminalPasteSafety.prepare("Hello.\n", forBundleID: nil), "Hello.\n")
    }

    func testRestoreIsSkippedWhenThePasteMayNotHaveLanded() {
        XCTAssertEqual(ClipboardRestorePolicy.decideAtRestore(pastedInto: 42, frontmostNow: 42, voxPID: 7), .restore)
        XCTAssertNotEqual(ClipboardRestorePolicy.decideAtRestore(pastedInto: 42, frontmostNow: 43, voxPID: 7), .restore)
        XCTAssertNotEqual(ClipboardRestorePolicy.decideAtRestore(pastedInto: 7, frontmostNow: 7, voxPID: 7), .restore)
        XCTAssertNotEqual(ClipboardRestorePolicy.decideAtRestore(pastedInto: nil, frontmostNow: 42, voxPID: 7), .restore)
    }

    func testTransientMarkerIsOneOfTheSensitiveTypes() {
        XCTAssertTrue(ClipboardRestorePolicy.sensitiveTypes.contains(ClipboardRestorePolicy.transientMarker))
    }
}
