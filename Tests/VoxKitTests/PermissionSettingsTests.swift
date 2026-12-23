import XCTest
@testable import VoxKit

final class PermissionSettingsTests: XCTestCase {
    func testAccessibilityURLOpensThePrivacyPane() {
        XCTAssertEqual(
            PermissionSettingsPane.accessibility.settingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
    }

    func testMicrophoneURLOpensThePrivacyPane() {
        XCTAssertEqual(
            PermissionSettingsPane.microphone.settingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
    }

    func testHintsSayVoxNotWhisper() {
        for pane in PermissionSettingsPane.allCases {
            XCTAssertTrue(pane.alreadyListedHint.contains("Vox"))
            XCTAssertFalse(pane.alreadyListedHint.localizedCaseInsensitiveContains("whisper"))
        }
        XCTAssertEqual(
            PermissionSettingsPane.accessibility.alreadyListedHint,
            "If Vox is already listed, switch it off and on, or remove it with − and add it again."
        )
    }

    func testDefaultPolicyIsEverySecondForTwoMinutes() {
        let policy = PermissionPollPolicy()
        XCTAssertEqual(policy.interval, 1)
        XCTAssertEqual(policy.timeout, 120)
        XCTAssertEqual(policy.maxPolls, 120)
    }

    func testStopsOnceGranted() {
        let policy = PermissionPollPolicy()
        XCTAssertFalse(policy.shouldPollAgain(elapsed: 0, granted: true))
        XCTAssertFalse(policy.shouldPollAgain(elapsed: 30, granted: true))
    }

    func testKeepsPollingUntilTimeout() {
        let policy = PermissionPollPolicy()
        XCTAssertTrue(policy.shouldPollAgain(elapsed: 0, granted: false))
        XCTAssertTrue(policy.shouldPollAgain(elapsed: 119, granted: false))
        XCTAssertFalse(policy.shouldPollAgain(elapsed: 119.5, granted: false))
        XCTAssertFalse(policy.shouldPollAgain(elapsed: 120, granted: false))
    }

    func testSimulatedLoopRunsBoundedNumberOfChecks() {
        let policy = PermissionPollPolicy(interval: 1, timeout: 5)
        var elapsed: TimeInterval = 0
        var checks = 0
        while policy.shouldPollAgain(elapsed: elapsed, granted: false) {
            elapsed += policy.interval
            checks += 1
        }
        XCTAssertEqual(checks, policy.maxPolls)
        XCTAssertEqual(checks, 5)
    }

    func testZeroIntervalNeverSpins() {
        let policy = PermissionPollPolicy(interval: 0, timeout: 10)
        XCTAssertEqual(policy.maxPolls, 0)
        XCTAssertFalse(policy.shouldPollAgain(elapsed: 0, granted: false))
    }
}
