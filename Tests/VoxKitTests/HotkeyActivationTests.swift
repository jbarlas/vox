import XCTest
@testable import VoxKit

final class HotkeyActivationTests: XCTestCase {
    private func machine(_ activation: HotkeyConfig.Activation) -> HotkeyActivationMachine {
        HotkeyActivationMachine(activation: activation, tapMaxDuration: 0.3, doubleTapWindow: 0.3)
    }

    // MARK: - Hold or double-tap

    func testHoldIsPushToTalk() {
        var m = machine(.holdOrDoubleTap)
        XCTAssertEqual(m.press(at: 0), [.start])
        XCTAssertEqual(m.release(at: 2.0), [.stop])
        XCTAssertEqual(m.phase, .idle)
        XCTAssertFalse(m.isLocked)
    }

    func testHoldJustOverTapThresholdStopsOnRelease() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        XCTAssertEqual(m.release(at: 0.31), [.stop])
    }

    func testDoubleTapLocksAndNextTapStops() {
        var m = machine(.holdOrDoubleTap)
        XCTAssertEqual(m.press(at: 0), [.start])
        XCTAssertEqual(m.release(at: 0.1), [.scheduleTapTimeout(0.3)])
        XCTAssertEqual(m.press(at: 0.25), [.locked])
        XCTAssertTrue(m.isLocked)
        XCTAssertEqual(m.release(at: 0.3), [])
        XCTAssertEqual(m.phase, .locked)
        // The tap timer from the first tap fires late and must not cancel.
        XCTAssertEqual(m.tapWindowElapsed(at: 0.4), [])
        XCTAssertEqual(m.phase, .locked)
        // Hands-free for as long as it takes.
        XCTAssertEqual(m.press(at: 30), [.stop])
        XCTAssertEqual(m.release(at: 30.05), [])
        XCTAssertEqual(m.phase, .idle)
    }

    /// Ctrl+Option stay held and only Space is tapped twice: Carbon sends a
    /// press/release pair per Space tap, fast.
    func testDoubleTapOfTheKeyWithModifiersHeldLocks() {
        var m = machine(.holdOrDoubleTap)
        XCTAssertEqual(m.press(at: 10.000), [.start])
        XCTAssertEqual(m.release(at: 10.070), [.scheduleTapTimeout(0.3)])
        XCTAssertEqual(m.press(at: 10.180), [.locked])
        XCTAssertEqual(m.release(at: 10.250), [])
        XCTAssertTrue(m.isLocked)
        // A third tap of Space (modifiers still held) stops it.
        XCTAssertEqual(m.press(at: 25.0), [.stop])
        XCTAssertEqual(m.release(at: 25.06), [])
        XCTAssertEqual(m.phase, .idle)
    }

    /// The whole chord is released and pressed again: slower, but the same
    /// press/release pairs from Carbon.
    func testDoubleTapThatRepressesTheWholeChordLocks() {
        var m = machine(.holdOrDoubleTap)
        XCTAssertEqual(m.press(at: 10.000), [.start])
        XCTAssertEqual(m.release(at: 10.140), [.scheduleTapTimeout(0.3)])
        XCTAssertEqual(m.press(at: 10.400), [.locked])
        XCTAssertEqual(m.release(at: 10.520), [])
        XCTAssertTrue(m.isLocked)
    }

    /// Holding Space with the modifiers down is plain push-to-talk.
    func testHoldingTheKeyWithModifiersHeldIsPushToTalk() {
        var m = machine(.holdOrDoubleTap)
        XCTAssertEqual(m.press(at: 10.0), [.start])
        XCTAssertEqual(m.release(at: 14.2), [.stop])
        XCTAssertFalse(m.isLocked)
    }

    func testSecondTapExactlyAtDeadlineStillLocks() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        _ = m.release(at: 0.1)
        XCTAssertEqual(m.press(at: 0.4), [.locked])
    }

    func testSingleTapIsCancelledWhenWindowElapses() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        _ = m.release(at: 0.1)
        XCTAssertEqual(m.tapWindowElapsed(at: 0.2), [], "timer fired early: not yet")
        XCTAssertEqual(m.tapWindowElapsed(at: 0.4), [.cancel])
        XCTAssertEqual(m.phase, .idle)
    }

    func testSecondPressAfterDeadlineCancelsInsteadOfLocking() {
        // The timer callback hasn't run yet, but the press is too late.
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        _ = m.release(at: 0.1)
        XCTAssertEqual(m.press(at: 0.5), [.cancel])
        XCTAssertEqual(m.release(at: 0.6), [], "release of that press does nothing")
        XCTAssertEqual(m.phase, .idle)
        XCTAssertEqual(m.press(at: 1.0), [.start], "the next press starts fresh")
    }

    func testHoldAfterLockStopsOnPressAndIgnoresRelease() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        _ = m.release(at: 0.1)
        _ = m.press(at: 0.2)
        _ = m.release(at: 0.25)
        XCTAssertEqual(m.press(at: 5), [.stop])
        // Held for a long time after stopping: the release must not start or
        // stop anything, and a repeated press while held is ignored.
        XCTAssertEqual(m.press(at: 6), [])
        XCTAssertEqual(m.release(at: 8), [])
        XCTAssertEqual(m.phase, .idle)
    }

    func testSecondTapHeldLongStaysLocked() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        _ = m.release(at: 0.1)
        XCTAssertEqual(m.press(at: 0.2), [.locked])
        XCTAssertEqual(m.release(at: 3.0), [], "holding the second tap doesn't turn it into push-to-talk")
        XCTAssertTrue(m.isLocked)
    }

    func testRecordingEndingOnSilenceWhileLockedResets() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        _ = m.release(at: 0.1)
        _ = m.press(at: 0.2)
        _ = m.release(at: 0.3)
        m.recordingEnded()
        XCTAssertEqual(m.phase, .idle)
        XCTAssertEqual(m.press(at: 10), [.start])
    }

    func testRecordingEndingWhileHeldSwallowsRelease() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        m.recordingEnded()  // duration cap hit while still holding
        XCTAssertEqual(m.release(at: 200), [])
        XCTAssertEqual(m.phase, .idle)
    }

    func testRecordingEndingDuringTapWindowResets() {
        var m = machine(.holdOrDoubleTap)
        _ = m.press(at: 0)
        _ = m.release(at: 0.1)
        m.recordingEnded()
        XCTAssertEqual(m.tapWindowElapsed(at: 0.4), [])
        XCTAssertEqual(m.press(at: 0.45), [.start])
    }

    // MARK: - Other modes

    func testPressAndHoldNeverWaitsForASecondTap() {
        var m = machine(.pressAndHold)
        XCTAssertEqual(m.press(at: 0), [.start])
        XCTAssertEqual(m.release(at: 0.05), [.stop])
        XCTAssertEqual(m.press(at: 0.1), [.start])
        XCTAssertEqual(m.release(at: 0.15), [.stop])
    }

    func testToggleStartsOnPressAndStopsOnNextPress() {
        var m = machine(.toggle)
        XCTAssertEqual(m.press(at: 0), [.start])
        XCTAssertEqual(m.release(at: 0.1), [])
        XCTAssertTrue(m.isLocked)
        XCTAssertEqual(m.press(at: 4), [.stop])
        XCTAssertEqual(m.release(at: 4.1), [])
        XCTAssertEqual(m.phase, .idle)
    }

    func testMenuBarStartedDictationStopsOnNextPress() {
        for activation in HotkeyConfig.Activation.allCases {
            var m = machine(activation)
            m.dictationStartedElsewhere()
            XCTAssertEqual(m.press(at: 1), [.stop], "\(activation)")
            XCTAssertEqual(m.release(at: 1.1), [], "\(activation)")
        }
    }

    // MARK: - Config

    func testUnknownActivationDecodesAsPressAndHold() throws {
        let data = Data(#"["fromTheFuture","toggle","holdOrDoubleTap"]"#.utf8)
        let decoded = try JSONDecoder().decode([HotkeyConfig.Activation].self, from: data)
        XCTAssertEqual(decoded, [.pressAndHold, .toggle, .holdOrDoubleTap])
    }

    func testNewConfigsDefaultToHoldOrDoubleTap() {
        XCTAssertEqual(VoxConfig().hotkey.activation, .holdOrDoubleTap)
    }

    func testRestoreClipboardDefaultsOnAndIsSettable() throws {
        var config = VoxConfig()
        XCTAssertTrue(config.output.restoresClipboardAfterPaste)
        XCTAssertEqual(try ConfigKeys.get("output.restore_clipboard_after_paste", from: config), "true")
        try ConfigKeys.set("output.restore_clipboard_after_paste", to: "false", in: &config)
        XCTAssertFalse(config.output.restoresClipboardAfterPaste)
        try ConfigKeys.set("hotkey.activation", to: "holdOrDoubleTap", in: &config)
        XCTAssertEqual(config.hotkey.activation, .holdOrDoubleTap)
    }

    func testExistingConfigWithoutHotkeySectionKeepsPressAndHold() throws {
        let data = Data(#"{"schema_version": 1, "model": "base.en"}"#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let config = try decoder.decode(VoxConfig.self, from: data)
        XCTAssertEqual(config.hotkey.activation, .pressAndHold)
    }

    // MARK: - Clipboard restore policy

    func testRestoreSkipsConcealedOrTransientClipboard() {
        XCTAssertNotEqual(
            ClipboardRestorePolicy.decide(
                previousTypes: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"],
                frontmostBundleID: "com.apple.TextEdit"
            ),
            .restore
        )
        XCTAssertNotEqual(
            ClipboardRestorePolicy.decide(previousTypes: ["org.nspasteboard.TransientType"], frontmostBundleID: nil),
            .restore
        )
    }

    func testRestoreSkipsLegacyTransientMarkers() {
        for marker in ["de.petermaurer.TransientPasteboardType", "Pasteboard generator type", "com.typeit4me.clipping"] {
            XCTAssertNotEqual(
                ClipboardRestorePolicy.decide(previousTypes: ["public.utf8-plain-text", marker], frontmostBundleID: nil),
                .restore,
                marker
            )
        }
    }

    func testRestoreSkipsRemoteDesktopTargets() {
        XCTAssertNotEqual(
            ClipboardRestorePolicy.decide(previousTypes: ["public.utf8-plain-text"], frontmostBundleID: "com.apple.ScreenSharing"),
            .restore
        )
    }

    func testRestoreProceedsForOrdinaryClipboardAndApp() {
        XCTAssertEqual(
            ClipboardRestorePolicy.decide(previousTypes: ["public.utf8-plain-text", "public.png"], frontmostBundleID: "com.apple.TextEdit"),
            .restore
        )
        XCTAssertEqual(ClipboardRestorePolicy.decide(previousTypes: [], frontmostBundleID: nil), .restore)
    }
}
