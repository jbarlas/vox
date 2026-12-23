import AppKit
import SwiftUI
import VoxCore
import VoxKit

/// Offscreen renders and a real-delivery check for "Send dictations to"
/// (`scripts/render-insights-snapshots.sh` runs both):
///
///     VOX_HOME=<scratch> VoxApp --render-send-to <out-dir>
///     VOX_HOME=<scratch> VoxApp --check-send-to-terminal
///
/// Renders use synthetic targets (a stubbed `TerminalSender`), so they never
/// list or write to the terminals on the Mac they run on. The check starts its
/// own tmux server on a private socket inside `VOX_HOME`, sends to its panes,
/// reads them back, and exits non-zero on a wrong result. It is skipped
/// (exit 0) when tmux isn't installed. It never touches iTerm2 or the
/// user's tmux server.
@MainActor
enum SendToSnapshot {
    static func runIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        if arguments.contains("--check-send-to-terminal") {
            exit(SendToCheck.run(home: scratchHome()))
        }
        guard let index = arguments.firstIndex(of: "--render-send-to") else { return false }
        let home = scratchHome()
        let output = URL(fileURLWithPath: arguments.count > index + 1 ? arguments[index + 1] : ".")
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        render(home: home, to: output)
        exit(0)
    }

    private static func scratchHome() -> String {
        guard let home = ProcessInfo.processInfo.environment["VOX_HOME"], !home.isEmpty else {
            FileHandle.standardError.write(Data("error: set VOX_HOME to a scratch directory\n".utf8))
            exit(2)
        }
        return home
    }

    static let demoTargets = [
        SendTarget(kind: .tmux(paneID: "%3", serverPID: 4242), title: "vox · claude", detail: "tmux vox:2.0 · iTerm2",
                   app: AppRef(bundleID: ITermScript.bundleID, name: "iTerm2")),
        SendTarget(kind: .tmux(paneID: "%7", serverPID: 4242), title: "api · zsh", detail: "tmux api:1.0 · iTerm2",
                   app: AppRef(bundleID: ITermScript.bundleID, name: "iTerm2")),
        SendTarget(kind: .iTerm(sessionID: "DEMO-SESSION"), title: "notes", detail: "iTerm2 session",
                   app: AppRef(bundleID: ITermScript.bundleID, name: "iTerm2")),
    ]
    static let demoText = "The summary card should lead with the decision, then the numbers. Move the chart below it."

    private static func phase(after delivery: Delivery) -> HUDPhase {
        var machine = HUDStateMachine()
        machine.send(.began)
        machine.send(.delivered(delivery))
        return machine.phase
    }

    private static func render(home: String, to output: URL) {
        VoxTheme.offscreenRender = true
        let paths = VoxPaths(supportDirectory: URL(fileURLWithPath: home))
        let state = AppState(paths: paths, tracksApps: false)
        state.terminalSender = TerminalSender(stub: .init(targets: demoTargets))
        state.sendTargets = demoTargets
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for pinned in [false, true] {
                state.sendTarget = pinned ? demoTargets[0] : nil
                let url = output.appendingPathComponent("popover-send-to-\(pinned ? "pinned" : "unpinned")-\(scheme).png")
                InsightsSnapshot.render(
                    PopoverView(state: state).frame(width: 320, height: 520, alignment: .top),
                    size: CGSize(width: 320, height: 520), appearance: appearance, to: url
                )
                print(url.path)
            }
            state.sendTarget = nil
            // A pin that couldn't be checked (tmux or iTerm2 didn't answer).
            // Not listed, and the check can't tell: the popover re-lists
            // while rendering, so the stub answers as iTerm2 would.
            state.terminalSender = TerminalSender(stub: .init(targets: Array(demoTargets.prefix(2)), presence: .unknown))
            state.sendTarget = demoTargets[2]
            state.markSendTargetUnconfirmedForRender()
            let unconfirmedURL = output.appendingPathComponent("popover-send-to-unconfirmed-\(scheme).png")
            InsightsSnapshot.render(
                PopoverView(state: state).frame(width: 320, height: 520, alignment: .top),
                size: CGSize(width: 320, height: 520), appearance: appearance, to: unconfirmedURL
            )
            print(unconfirmedURL.path)
            state.sendTarget = nil
            state.terminalSender = TerminalSender(stub: .init(targets: demoTargets))
            for (name, extra) in [("", 0), ("-queued", 2)] {
                let model = SendFallbackModel()
                model.queue.hold(demoText, reason: "vox · claude has closed, so nothing was sent. Unpinned.")
                for index in 0..<extra { model.queue.hold("Synthetic held dictation \(index + 2).", reason: "iTerm2 didn't answer") }
                let fallback = SendFallbackView(model: model, state: state)
                    .padding(20)
                    .background(WindowBackdrop())
                let fallbackSize = CGSize(width: SendFallbackController.size.width + 40, height: SendFallbackController.size.height + 40)
                let fallbackURL = output.appendingPathComponent("send-fallback\(name)-\(scheme).png")
                InsightsSnapshot.render(fallback, size: fallbackSize, appearance: appearance, to: fallbackURL)
                print(fallbackURL.path)
            }

            let meter = MeterBox()
            let capsules: [(String, HUDPhase, String?)] = [
                ("recording-pinned", .recording(since: Date().addingTimeInterval(-7)), "vox · claude"),
                ("sent", phase(after: Delivery(destination: .none, transcriptIsEmpty: false, mode: "raw", usedLLM: false, sentTo: "vox · claude")), nil),
                ("not-sent", phase(after: Delivery(destination: .none, transcriptIsEmpty: false, mode: "raw", usedLLM: false, notSent: "vox · claude has closed, so nothing was sent. Unpinned.")), nil),
            ]
            for (name, phase, sendTo) in capsules {
                let view = HUDCapsule(phase: phase, meter: meter, sendTo: sendTo)
                    .padding(20)
                    .frame(width: 480, height: 84)
                    .background(WindowBackdrop())
                let url = output.appendingPathComponent("hud-\(name)-\(scheme).png")
                InsightsSnapshot.render(view, size: CGSize(width: 480, height: 84), appearance: appearance, to: url)
                print(url.path)
            }
        }
    }
}

/// Real delivery through tmux on a private server.
@MainActor
enum SendToCheck {
    static func run(home: String) -> Int32 {
        guard let tmuxURL = TerminalSender.tmuxBinary() else {
            print("check-send-to-terminal: tmux not installed; skipped")
            return 0
        }
        let socket = URL(fileURLWithPath: home).appendingPathComponent("send-check.tmux").path
        func tmux(_ args: [String]) -> String? {
            guard let result = TerminalSender.run(tmuxURL, ["-S", socket, "-f", "/dev/null"] + args), result.status == 0 else { return nil }
            return result.out
        }
        defer { _ = tmux(["kill-server"]) }
        var failures: [String] = []
        func expect(_ ok: Bool, _ message: String) {
            if !ok { failures.append(message) }
        }
        // Two panes running `cat` on a cooked tty: what's typed is echoed, and
        // a Return would make cat print the line a second time. One asks for
        // bracketed paste; `cat -v` shows its markers as ^[[200~ … ^[[201~.
        guard tmux(["new-session", "-d", "-s", "plain", "-x", "200", "-y", "20", "cat"]) != nil,
            tmux(["new-session", "-d", "-s", "bracketed", "-x", "200", "-y", "20", "sh -c 'printf \"\\033[?2004h\"; exec cat -v'"]) != nil
        else {
            print("check-send-to-terminal: couldn't start a private tmux server")
            return 1
        }
        Thread.sleep(forTimeInterval: 0.5)
        let sender = TerminalSender(tmuxSocket: socket)
        let targets = sender.listTargets()
        let plain = targets.first { $0.title.hasPrefix("plain") }
        let bracketed = targets.first { $0.title.hasPrefix("bracketed") }
        expect(targets.count == 2 && plain != nil && bracketed != nil, "lists both panes (got \(targets.map(\.title)))")
        expect(plain?.app == nil, "a detached session has no host app")

        func screen(_ session: String) -> String {
            Thread.sleep(forTimeInterval: 0.4)
            return tmux(["capture-pane", "-p", "-t", "\(session):"]) ?? ""
        }
        if let plain {
            let outcome = sender.send("First line.\nSecond line.\n\n", to: plain)
            expect(outcome == .sent, "plain pane: sent (got \(outcome))")
            let text = screen("plain")
            expect(text.contains("First line. Second line."), "plain pane: lines joined into one")
            expect(text.components(separatedBy: "First line.").count == 2, "plain pane: no Return pressed (cat echoed the line once)")
        }
        if let bracketed {
            let outcome = sender.send("One.\nTwo.\u{1B}[201~x", to: bracketed)
            expect(outcome == .sent, "bracketed pane: sent (got \(outcome))")
            let text = screen("bracketed")
            expect(text.contains("^[[200~"), "bracketed pane: paste is bracketed")
            // ESC is stripped, so the fake marker arrives as plain text and
            // the paste only ends at tmux's own marker.
            expect(text.contains("Two.[201~x") && !text.contains("^[[201~x"), "bracketed pane: an embedded end marker was defused")
        }
        if let plain {
            expect(sender.presence(of: plain) == .present, "an open pane is present")
            _ = tmux(["kill-session", "-t", "plain"])
            expect(sender.send("Hello", to: plain) == .targetGone, "a closed pane reports targetGone")
            expect(sender.presence(of: plain) == .gone, "a closed pane is confirmed gone")
        }
        if let bracketed {
            // The same pane id on a new server is not the pinned target.
            _ = tmux(["kill-server"])
            _ = tmux(["new-session", "-d", "-s", "bracketed", "cat"])
            Thread.sleep(forTimeInterval: 0.3)
            expect(sender.send("Hello", to: bracketed) == .targetGone, "a restarted server's pane is not the pinned one")
            _ = tmux(["kill-server"])
            expect(sender.presence(of: bracketed) == .gone, "no tmux server running: the pane is confirmed gone")
        }
        // Held text is hidden from screen capture unless the user opts in;
        // the panel is built but never shown.
        let fallback = SendFallbackController()
        expect(fallback.preparedPanel().sharingType == NSWindow.SharingType.none, "held text excluded from screen capture by default")
        fallback.hidesFromCapture = false
        expect(fallback.preparedPanel().sharingType == .readOnly, "opt-in shows held text in screen capture")
        fallback.hidesFromCapture = true
        expect(fallback.preparedPanel().sharingType == NSWindow.SharingType.none, "opting out again excludes it")
        if failures.isEmpty {
            print("check-send-to-terminal: ok")
            return 0
        }
        for failure in failures { print("check-send-to-terminal: FAIL \(failure)") }
        return 1
    }
}
