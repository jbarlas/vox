import XCTest

@testable import VoxKit

/// Sending a dictation to a pinned terminal: parsing tmux and iTerm2
/// output, making the text safe, and the fail-closed pin rules. Synthetic
/// panes, sessions and pids only.
final class SendTargetTests: XCTestCase {
    private let iterm = AppRef(bundleID: "com.googlecode.iterm2", name: "iTerm2")

    private func pane(_ id: String = "%3", server: Int32 = 4242, session: String = "vox", command: String = "claude", bracketed: Bool = true) -> TmuxPane {
        TmuxPane(serverPID: server, paneID: id, session: session, windowIndex: 2, paneIndex: 0, command: command, bracketedPaste: bracketed, path: "/tmp/demo")
    }

    // MARK: TerminalText

    func testNeverEndsInReturn() {
        XCTAssertEqual(TerminalText.prepare("Run the tests.\n\n", keepNewlines: true), "Run the tests.")
        XCTAssertEqual(TerminalText.prepare("Run the tests.  \r\n", keepNewlines: false), "Run the tests.")
    }

    func testStripsEscapeAndOtherControlCharacters() {
        // ESC would end a bracketed paste early ("\u{1B}[201~") and turn the
        // rest into keystrokes.
        let hostile = "ok\u{1B}[201~rm -rf x\u{07}\u{7F}\u{9B}done"
        XCTAssertEqual(TerminalText.prepare(hostile, keepNewlines: true), "ok[201~rm -rf xdone")
    }

    func testTabsBecomeSpaces() {
        XCTAssertEqual(TerminalText.prepare("a\tb", keepNewlines: true), "a b")
    }

    func testWithoutBracketedPasteLinesAreJoined() {
        let text = "First point.\n\nSecond point. \r\n  Third.\u{2029}Fourth."
        XCTAssertEqual(TerminalText.prepare(text, keepNewlines: false), "First point. Second point. Third. Fourth.")
    }

    func testWithBracketedPasteInnerNewlinesStay() {
        XCTAssertEqual(TerminalText.prepare("One.\r\nTwo.\n", keepNewlines: true), "One.\nTwo.")
    }

    func testOnlyWhitespaceLeavesNothing() {
        XCTAssertEqual(TerminalText.prepare(" \n\t\u{1B}\n", keepNewlines: false), "")
    }

    // MARK: tmux

    func testParsesPanes() {
        let output = [
            "4242\t%3\tvox\t2\t0\tclaude\t1\t/Users/demo/Code/vox",
            "4242\t%7\tapi\t1\t0\tzsh\t0\t/tmp/a\tb",
            "garbage line",
            "4242\tnot-a-pane\tx\t1\t0\tzsh\t0\t/",
        ].joined(separator: "\n")
        let panes = TmuxPane.parse(output)
        XCTAssertEqual(panes.count, 2)
        XCTAssertEqual(panes[0], TmuxPane(serverPID: 4242, paneID: "%3", session: "vox", windowIndex: 2, paneIndex: 0, command: "claude", bracketedPaste: true, path: "/Users/demo/Code/vox"))
        XCTAssertFalse(panes[1].bracketedPaste)
        // The path is last, so a tab inside it survives.
        XCTAssertEqual(panes[1].path, "/tmp/a\tb")
    }

    func testListFormatHasEveryParsedField() {
        XCTAssertEqual(TmuxPane.listFormat.split(separator: "\t").count, 8)
        XCTAssertTrue(TmuxPane.listFormat.contains("#{bracket_paste_flag}"))
    }

    func testPaneTargetNamesAndIdentity() {
        let target = pane().target(app: iterm)
        XCTAssertEqual(target.title, "vox · claude")
        XCTAssertEqual(target.detail, "tmux vox:2.0 · iTerm2")
        XCTAssertEqual(target.app, iterm)
        // A restarted server reuses %3; the pin must not follow it.
        XCTAssertNotEqual(target.id, pane(server: 9999).target(app: iterm).id)
    }

    func testParsesClients() {
        let clients = TmuxClient.parse("501\t/dev/ttys004\tvox\nbad\n")
        XCTAssertEqual(clients, [TmuxClient(pid: 501, session: "vox", tty: "/dev/ttys004")])
    }

    func testHostAppWalksParents() {
        // tmux client 900 ← zsh 800 ← login 700 ← iTerm2 600.
        let parents: [Int32: Int32] = [900: 800, 800: 700, 700: 600, 600: 1]
        let apps: [Int32: AppRef] = [600: iterm]
        let found = HostApp.resolve(pid: 900, parent: { parents[$0] }, app: { apps[$0] })
        XCTAssertEqual(found, iterm)
        XCTAssertNil(HostApp.resolve(pid: 900, parent: { parents[$0] }, app: { _ in nil }))
        // A loop in a bogus table can't spin forever.
        XCTAssertNil(HostApp.resolve(pid: 5, parent: { $0 == 5 ? 6 : 5 }, app: { _ in nil }))
    }

    // MARK: iTerm2

    func testParsesITermSessions() {
        let sessions = ITermScript.parseList("A1-B2\t/dev/ttys001\tnotes \n\t/dev/x\tno id\n")
        XCTAssertEqual(sessions, [ITermScript.Session(id: "A1-B2", tty: "/dev/ttys001", name: "notes")])
        XCTAssertEqual(sessions[0].target.app?.bundleID, ITermScript.bundleID)
    }

    func testWriteScriptNeverPressesReturnAndEscapes() {
        let script = ITermScript.write(sessionID: "S\"1", text: #"say "hi" \ bye"#)
        XCTAssertTrue(script.contains(#"write text "say \"hi\" \\ bye" newline no"#))
        XCTAssertTrue(script.contains(#"is "S\"1""#))
    }

    func testEscapeCannotBreakOutOfTheLiteral() {
        let escaped = ITermScript.escape("a\"\nend tell\r\u{2028}x")
        XCTAssertFalse(escaped.contains("\n"))
        XCTAssertFalse(escaped.contains("\r"))
        XCTAssertEqual(escaped, "a\\\"end tellx")
    }

    // MARK: List

    func testListSkipsITermSessionsShowingTmux() {
        let clients = [TmuxClient(pid: 900, session: "vox", tty: "/dev/ttys004")]
        let sessions = [
            ITermScript.Session(id: "S1", tty: "/dev/ttys004", name: "tmux"),
            ITermScript.Session(id: "S2", tty: "/dev/ttys009", name: "notes"),
        ]
        let list = SendTargetList.build(panes: [pane(), pane("%9", session: "detached")], clients: clients, iTermSessions: sessions) { pid in
            pid == 900 ? self.iterm : nil
        }
        XCTAssertEqual(list.map(\.title), ["vox · claude", "detached · claude", "notes"])
        XCTAssertEqual(list[0].app, iterm)
        // No client attached: Vox can't tell which app shows it.
        XCTAssertNil(list[1].app)
    }

    // MARK: Pin policy

    func testRouteFollowsThePinFromStartToFinish() {
        let a = pane().target(app: iterm)
        let b = pane("%8").target(app: iterm)
        XCTAssertEqual(SendPinPolicy.route(pinnedAtStart: nil, pinnedNow: nil), .normal)
        // Pinned mid-dictation: this dictation was meant for the app in front.
        XCTAssertEqual(SendPinPolicy.route(pinnedAtStart: nil, pinnedNow: a), .normal)
        XCTAssertEqual(SendPinPolicy.route(pinnedAtStart: a, pinnedNow: a), .target(a))
        // Unpinned or re-pinned while transcribing: never guess.
        XCTAssertEqual(SendPinPolicy.route(pinnedAtStart: a, pinnedNow: nil), .holdForUser)
        XCTAssertEqual(SendPinPolicy.route(pinnedAtStart: a, pinnedNow: b), .holdForUser)
    }

    func testOnlyAGoneTargetIsUnpinned() {
        XCTAssertTrue(SendPinPolicy.clearsPin(after: .targetGone))
        XCTAssertFalse(SendPinPolicy.clearsPin(after: .failed("timeout")))
        XCTAssertFalse(SendPinPolicy.clearsPin(after: .sent))
        XCTAssertFalse(SendPinPolicy.clearsPin(after: .nothingToSend))
    }

    // MARK: HUD wording

    func testHUDSaysWhereTheTextWent() {
        let sent = HUDStateMachine.phase(for: Delivery(destination: .autoPaste, transcriptIsEmpty: false, mode: "raw", usedLLM: false, sentTo: "vox · claude"))
        XCTAssertEqual(sent, .succeeded(HUDOutcome(title: "Sent to vox · claude")))
        let notSent = HUDStateMachine.phase(for: Delivery(destination: .autoPaste, transcriptIsEmpty: false, mode: "raw", usedLLM: false, notSent: "vox · claude has closed"))
        XCTAssertEqual(notSent, .failed(HUDFailure(title: "Not sent", detail: "vox · claude has closed")))
        let raw = HUDStateMachine.phase(for: Delivery(destination: .autoPaste, transcriptIsEmpty: false, mode: "smooth", usedLLM: true, modeError: .llm("timed out"), sentTo: "vox · claude"))
        guard case .failed(let failure) = raw else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.fallbackNote, "Raw transcript sent instead")
    }

    // MARK: Presence (#3: a failed listing never unpins)

    func testTmuxPresence() {
        let ok = "4242\t%3\t1\n"
        XCTAssertEqual(TargetPresence.tmux(status: 0, out: ok, err: "", pane: "%3", serverPID: 4242), .present)
        // A gone id resolves to the current pane, with an empty pane_id.
        XCTAssertEqual(TargetPresence.tmux(status: 0, out: "4242\t\t0\n", err: "", pane: "%3", serverPID: 4242), .gone)
        // What tmux 3.8 really prints for a closed pane: trailing tabs.
        XCTAssertEqual(TargetPresence.tmux(status: 0, out: "4242\t\t\n", err: "", pane: "%3", serverPID: 4242), .gone)
        XCTAssertEqual(TargetPresence.tmux(status: 0, out: "4242\t%1\t0\n", err: "", pane: "%3", serverPID: 4242), .gone)
        // Same id on a restarted server.
        XCTAssertEqual(TargetPresence.tmux(status: 0, out: "5151\t%3\t1\n", err: "", pane: "%3", serverPID: 4242), .gone)
        XCTAssertEqual(TargetPresence.tmux(status: 1, out: "", err: "can't find pane: %3", pane: "%3", serverPID: 4242), .gone)
        XCTAssertEqual(TargetPresence.tmux(status: 1, out: "", err: "no server running on /tmp/tmux-501/default", pane: "%3", serverPID: 4242), .gone)
        // Timed out, or a failure that says nothing about the pane.
        XCTAssertEqual(TargetPresence.tmux(status: nil, out: "", err: "", pane: "%3", serverPID: 4242), .unknown)
        XCTAssertEqual(TargetPresence.tmux(status: 1, out: "", err: "lost server", pane: "%3", serverPID: 4242), .unknown)
        XCTAssertEqual(TargetPresence.tmux(status: 0, out: "garbage", err: "", pane: "%3", serverPID: 4242), .unknown)
    }

    func testITermPresence() {
        let list = "S-1\t/dev/ttys001\tnotes\n"
        XCTAssertEqual(TargetPresence.iTerm(iTermRunning: true, listOutput: list, session: "S-1"), .present)
        XCTAssertEqual(TargetPresence.iTerm(iTermRunning: true, listOutput: list, session: "S-2"), .gone)
        XCTAssertEqual(TargetPresence.iTerm(iTermRunning: false, listOutput: nil, session: "S-1"), .gone)
        // osascript timed out, or Automation was refused: can't tell.
        XCTAssertEqual(TargetPresence.iTerm(iTermRunning: true, listOutput: nil, session: "S-1"), .unknown)
    }

    func testOnlyConfirmedGoneClearsPin() {
        XCTAssertTrue(SendPinPolicy.clearsPin(presence: .gone))
        XCTAssertFalse(SendPinPolicy.clearsPin(presence: .unknown))
        XCTAssertFalse(SendPinPolicy.clearsPin(presence: .present))
    }

    // MARK: Held text (#2: never dropped by a race)

    func testSecondFailureQueuesBehindFirst() {
        var queue = HeldTextQueue()
        queue.hold("A", reason: "gone")
        queue.hold("B", reason: "refused")
        XCTAssertEqual(queue.current?.text, "A")
        XCTAssertEqual(queue.waitingCount, 1)
        XCTAssertTrue(queue.remove(id: queue.current!.id))
        XCTAssertEqual(queue.current?.text, "B")
        XCTAssertEqual(queue.waitingCount, 0)
    }

    func testLateSendRemovesOnlyWhatItSent() {
        var queue = HeldTextQueue()
        queue.hold("A", reason: "gone")
        let sending = queue.beginSend()!
        // B fails while A's send is in flight.
        queue.hold("B", reason: "gone")
        XCTAssertNil(queue.beginSend(), "one send at a time")
        queue.finishSend(id: sending.id, delivered: true, reason: "")
        XCTAssertEqual(queue.items.map(\.text), ["B"])
        XCTAssertFalse(queue.isSending)
    }

    func testFailedSendKeepsItemWithNewReason() {
        var queue = HeldTextQueue()
        queue.hold("A", reason: "gone")
        let sending = queue.beginSend()!
        queue.finishSend(id: sending.id, delivered: false, reason: "iTerm2 didn't answer")
        XCTAssertEqual(queue.current?.text, "A")
        XCTAssertEqual(queue.current?.reason, "iTerm2 didn't answer")
    }

    func testItemBeingSentCantBeDismissed() {
        var queue = HeldTextQueue()
        queue.hold("A", reason: "gone")
        let sending = queue.beginSend()!
        XCTAssertFalse(queue.remove(id: sending.id))
        XCTAssertEqual(queue.items.count, 1)
    }

    // MARK: iTerm2 permission (never prompted by a listing)

    func testITermAccessFromStatus() {
        XCTAssertEqual(ITermAccess.from(status: 0), .granted)
        XCTAssertEqual(ITermAccess.from(status: -1744), .notAsked)
        XCTAssertEqual(ITermAccess.from(status: -1743), .denied)
        XCTAssertEqual(ITermAccess.from(status: -600), .notRunning)
        XCTAssertEqual(ITermAccess.from(status: -50), .denied, "an unexpected answer never leads to listing")
    }

    func testOnlyGrantedAccessLists() {
        XCTAssertTrue(ITermAccess.granted.mayList)
        for access in [ITermAccess.notAsked, .denied, .notRunning] {
            XCTAssertFalse(access.mayList, "\(access) would prompt or fail")
        }
    }

    /// A send or check that timed out is a failure the user sees, never
    /// "gone": the pin stays.
    func testTimeoutsNeverClearThePin() {
        XCTAssertFalse(SendPinPolicy.clearsPin(after: .failed("tmux didn't answer, so nothing was sent")))
        XCTAssertFalse(SendPinPolicy.clearsPin(after: .failed("iTerm2 didn't answer")))
        XCTAssertFalse(SendPinPolicy.clearsPin(presence: TargetPresence.tmux(status: nil, out: "", err: "", pane: "%3", serverPID: 1)))
        XCTAssertFalse(SendPinPolicy.clearsPin(presence: TargetPresence.iTerm(iTermRunning: true, listOutput: nil, session: "S-1")))
    }
}
