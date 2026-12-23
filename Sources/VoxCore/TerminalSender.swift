import AppKit
import CoreServices
import Darwin
import Foundation
import VoxKit

/// Lists the terminals Vox can send to, and writes a dictation into one,
/// without bringing it to the front: tmux through its CLI (`load-buffer` +
/// `paste-buffer -p`, bracketed when the pane asked for it), iTerm2 through
/// AppleScript `write text … newline no`. Never presses Return, never
/// touches the clipboard, and never falls back to pasting into the app in
/// front.
///
/// Every call blocks (each runs a short-lived process with a timeout), so
/// call it off the main thread. Nothing here leaves the Mac.
public struct TerminalSender: Sendable {
    /// A private tmux socket (`tmux -S`), for the offscreen check only. `nil`
    /// uses the user's default server, as `tmux` in a shell would.
    public var tmuxSocket: String?

    /// Fixed answers for offscreen renders, which must never list or write
    /// to the terminals on the Mac they run on.
    public struct Stub: Sendable {
        public var targets: [SendTarget]
        public var outcome: SendOutcome
        /// What `presence(of:)` answers; `nil` derives it from `targets`.
        public var presence: TargetPresence?
        public var iTermAccess: ITermAccess
        public init(
            targets: [SendTarget], outcome: SendOutcome = .sent, presence: TargetPresence? = nil, iTermAccess: ITermAccess = .granted
        ) {
            self.targets = targets
            self.outcome = outcome
            self.presence = presence
            self.iTermAccess = iTermAccess
        }
    }
    public var stub: Stub?

    public init(tmuxSocket: String? = nil, stub: Stub? = nil) {
        self.tmuxSocket = tmuxSocket
        self.stub = stub
    }

    private func tmux(_ arguments: [String], stdin: Data? = nil) -> (status: Int32, out: String, err: String)? {
        guard let binary = Self.tmuxBinary() else { return nil }
        return Self.run(binary, (tmuxSocket.map { ["-S", $0] } ?? []) + arguments, stdin: stdin)
    }

    // MARK: Listing

    /// tmux panes, plus iTerm2 sessions only once Vox may control iTerm2
    /// (`iTermAccess(ask: false)` is granted): listing never prompts.
    public func listTargets() -> [SendTarget] {
        if let stub { return stub.targets }
        let panes: [TmuxPane]
        let clients: [TmuxClient]
        panes = tmux(["list-panes", "-a", "-F", TmuxPane.listFormat]).map { TmuxPane.parse($0.out) } ?? []
        clients = tmux(["list-clients", "-F", TmuxClient.listFormat]).map { TmuxClient.parse($0.out) } ?? []
        var sessions: [ITermScript.Session] = []
        if Self.iTermIsRunning, iTermAccess(ask: false).mayList,
            let result = Self.osascript(ITermScript.list), result.status == 0
        {
            sessions = ITermScript.parseList(result.out)
        }
        return SendTargetList.build(panes: panes, clients: clients, iTermSessions: sessions, hostApp: Self.hostApp(forPID:))
    }

    /// Whether `target` still exists: `.unknown` when tmux or iTerm2
    /// couldn't answer (slow, or Automation not allowed), never a guess.
    public func presence(of target: SendTarget) -> TargetPresence {
        if let stub { return stub.presence ?? (stub.targets.contains(target) ? .present : .gone) }
        switch target.kind {
        case .tmux(let pane, let server):
            guard Self.tmuxBinary() != nil else { return .unknown }
            return tmuxPaneInfo(pane, server: server).presence
        case .iTerm(let session):
            let running = Self.iTermIsRunning
            let result = running ? Self.osascript(ITermScript.list) : nil
            return TargetPresence.iTerm(
                iTermRunning: running, listOutput: result.flatMap { $0.status == 0 ? $0.out : nil }, session: session
            )
        }
    }

    public func exists(_ target: SendTarget) -> Bool {
        presence(of: target) == .present
    }

    /// Whether Vox may control iTerm2. `ask: true` shows macOS's prompt if
    /// the user hasn't answered yet, and blocks until they do: only on the
    /// user's own pick of iTerm2, and off the main thread.
    public func iTermAccess(ask: Bool) -> ITermAccess {
        if let stub { return stub.iTermAccess }
        guard Self.iTermIsRunning else { return .notRunning }
        var address = AEAddressDesc()
        let created = ITermScript.bundleID.withCString { pointer in
            AECreateDesc(DescType(typeApplicationBundleID), pointer, strlen(pointer), &address)
        }
        guard created == noErr else { return .denied }
        defer { AEDisposeDesc(&address) }
        let status = AEDeterminePermissionToAutomateTarget(&address, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
        return ITermAccess.from(status: status)
    }

    // MARK: Sending

    public func send(_ text: String, to target: SendTarget) -> SendOutcome {
        if let stub { return stub.outcome }
        switch target.kind {
        case .tmux(let pane, let server): return sendTmux(text, pane: pane, server: server)
        case .iTerm(let session): return sendITerm(text, session: session)
        }
    }

    private func tmuxPaneInfo(_ pane: String, server: Int32) -> (presence: TargetPresence, bracketed: Bool) {
        let result = tmux(["display-message", "-p", "-t", pane, "#{pid}\t#{pane_id}\t#{bracket_paste_flag}"])
        // `-t %N` for a pane that's gone can resolve to the current pane
        // instead of failing; the id must come back unchanged.
        let presence = TargetPresence.tmux(
            status: result?.status, out: result?.out ?? "", err: result?.err ?? "", pane: pane, serverPID: server
        )
        let fields = (result?.out ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t").map(String.init)
        return (presence, presence == .present && fields.count == 3 && fields[2] == "1")
    }

    private func sendTmux(_ text: String, pane: String, server: Int32) -> SendOutcome {
        guard Self.tmuxBinary() != nil else { return .failed("tmux isn't installed where Vox can find it") }
        let info = tmuxPaneInfo(pane, server: server)
        switch info.presence {
        case .present: break
        case .gone: return .targetGone
        case .unknown: return .failed("tmux didn't answer, so nothing was sent")
        }
        let prepared = TerminalText.prepare(text, keepNewlines: info.bracketed)
        guard !prepared.isEmpty else { return .nothingToSend }
        let buffer = "vox-\(UUID().uuidString)"
        guard let load = tmux(["load-buffer", "-b", buffer, "-"], stdin: Data(prepared.utf8)), load.status == 0 else {
            return .failed("tmux couldn't take the text")
        }
        // -p: bracketed paste when the pane asked for it; -d: delete the
        // buffer afterwards, so the dictation doesn't linger in tmux.
        guard let paste = tmux(["paste-buffer", "-p", "-d", "-b", buffer, "-t", pane]), paste.status == 0 else {
            _ = tmux(["delete-buffer", "-b", buffer])
            return tmuxPaneInfo(pane, server: server).presence == .gone ? .targetGone : .failed("tmux couldn't paste into \(pane)")
        }
        return .sent
    }

    private func sendITerm(_ text: String, session: String) -> SendOutcome {
        // Never launch iTerm2 to deliver: if it quit, the session is gone.
        guard Self.iTermIsRunning else { return .targetGone }
        let prepared = TerminalText.prepare(text, keepNewlines: false)
        guard !prepared.isEmpty else { return .nothingToSend }
        guard let result = Self.osascript(ITermScript.write(sessionID: session, text: prepared)) else {
            return .failed("iTerm2 didn't answer")
        }
        if result.status != 0 {
            // -1743: the user hasn't allowed Vox to control iTerm2.
            if result.err.contains("-1743") {
                return .failed("Vox isn't allowed to control iTerm2. Allow it in System Settings › Privacy & Security › Automation.")
            }
            return .failed("iTerm2 refused the text")
        }
        return result.out.trimmingCharacters(in: .whitespacesAndNewlines) == "sent" ? .sent : .targetGone
    }

    // MARK: Helpers

    static var iTermIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: ITermScript.bundleID).isEmpty
    }

    /// A GUI app's PATH is minimal, so the usual install places are tried too.
    public static func tmuxBinary() -> URL? {
        let fromPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/tmux" }
        let candidates = fromPath + ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux", "/usr/bin/tmux"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    static func hostApp(forPID pid: Int32) -> AppRef? {
        HostApp.resolve(pid: pid, parent: parentPID) { pid in
            guard let app = NSRunningApplication(processIdentifier: pid),
                app.activationPolicy == .regular, let bundle = app.bundleIdentifier
            else { return nil }
            return AppRef(bundleID: bundle, name: app.localizedName)
        }
    }

    static func parentPID(_ pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    static func osascript(_ script: String) -> (status: Int32, out: String, err: String)? {
        run(URL(fileURLWithPath: "/usr/bin/osascript"), ["-"], stdin: Data(script.utf8), timeout: 5)
    }

    /// Runs a process and waits up to `timeout`; `nil` if it couldn't start
    /// or timed out (it is then terminated).
    public static func run(
        _ executable: URL, _ arguments: [String], stdin: Data? = nil, timeout: TimeInterval = 3
    ) -> (status: Int32, out: String, err: String)? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let out = Pipe(), err = Pipe(), input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        // Read both pipes while it runs, so a full pipe can't stall it.
        let group = DispatchGroup()
        var outData = Data(), errData = Data()
        group.enter()
        DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        if let stdin { input.fileHandleForWriting.write(stdin) }
        try? input.fileHandleForWriting.close()
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        _ = group.wait(timeout: .now() + 1)
        return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
    }
}
