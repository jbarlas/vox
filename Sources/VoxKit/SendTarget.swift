import Foundation

/// A terminal that Vox can write a dictation into directly, without bringing
/// it to the front: a tmux pane or an iTerm2 session. While one is pinned
/// ("Send dictations to"), every dictation goes there, whichever app is in
/// front, and the app in front keeps focus.
///
/// Delivery fails closed. If the target is gone or the write fails, the text
/// goes nowhere else: the app shows it with Copy and Send to… (see
/// `SendPinPolicy`).
public struct SendTarget: Equatable, Sendable, Hashable, Identifiable {
    public enum Kind: Equatable, Sendable, Hashable {
        /// `paneID` is tmux's `%N`. It is unique only within one tmux server,
        /// and a restarted server reuses ids, so the server's pid is part of
        /// the target: a pin never follows a reused id into another server.
        case tmux(paneID: String, serverPID: Int32)
        /// iTerm2's session `id`, a UUID that lasts as long as the session.
        case iTerm(sessionID: String)
    }

    public var kind: Kind
    /// Short name for menus and the HUD, e.g. "vox · claude".
    public var title: String
    /// Where it is, e.g. "tmux vox:2.0 · iTerm2".
    public var detail: String
    /// The app showing the target. Its mode and privacy rules apply to a
    /// dictation sent there, because that is where the text lands. `nil`
    /// when Vox can't tell (a tmux session with no client attached): the
    /// default mode applies.
    public var app: AppRef?

    public init(kind: Kind, title: String, detail: String, app: AppRef? = nil) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.app = app
    }

    public var id: String {
        switch kind {
        case .tmux(let pane, let server): return "tmux:\(server):\(pane)"
        case .iTerm(let session): return "iterm:\(session)"
        }
    }
}

/// What happened when Vox tried to write to a target.
public enum SendOutcome: Equatable, Sendable {
    case sent
    /// The pane or session no longer exists (or the tmux server restarted).
    case targetGone
    /// Nothing left to send once the text was made safe (only whitespace or
    /// control characters).
    case nothingToSend
    case failed(String)
}

/// Rules for a pinned target over one dictation's lifetime.
public enum SendPinPolicy {
    /// Where a finished dictation goes. `pinnedAtStart` is the pin when the
    /// dictation began; `pinnedNow` the pin as it finishes.
    /// - `.target`: send it there.
    /// - `.holdForUser`: it began pinned but the pin changed or was cleared
    ///   meanwhile. Send it nowhere on a guess; show it with Copy and
    ///   Send to….
    /// - `.normal`: no pin was involved; the usual output applies.
    public enum Route: Equatable, Sendable {
        case target(SendTarget)
        case holdForUser
        case normal
    }

    public static func route(pinnedAtStart: SendTarget?, pinnedNow: SendTarget?) -> Route {
        guard let start = pinnedAtStart else { return .normal }
        guard let now = pinnedNow, now.id == start.id else { return .holdForUser }
        return .target(start)
    }

    /// After a failed send: whether to clear the pin. A target that's gone
    /// can't come back (ids are never reused within a server, and a new
    /// server has a new pid), so it is unpinned. Other failures keep the pin:
    /// the next dictation may succeed, and the user sees each failure.
    public static func clearsPin(after outcome: SendOutcome) -> Bool {
        outcome == .targetGone
    }
}

/// Makes dictated text safe to write into a terminal.
///
/// - Control characters (C0 except newline and tab, DEL, and C1) are removed.
///   ESC in particular could end a bracketed paste early and turn the rest
///   into keystrokes.
/// - Tabs become spaces (a tab is completion in most shells).
/// - Trailing whitespace and newlines are dropped, so nothing ends in Return.
/// - Without bracketed paste (`keepNewlines == false`), every line break,
///   and the spaces around it, becomes one space: an inner newline would run
///   the line before it.
public enum TerminalText {
    public static func prepare(_ text: String, keepNewlines: Bool) -> String {
        var scalars = String.UnicodeScalarView()
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value == 0x0D {
                scalars.append("\n")
                previousWasCR = true
                continue
            }
            defer { previousWasCR = false }
            if value == 0x0A {
                if !previousWasCR { scalars.append("\n") }
                continue
            }
            if value == 0x09 {
                scalars.append(" ")
                continue
            }
            if value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value) { continue }
            // Line and paragraph separators act as line breaks.
            if value == 0x2028 || value == 0x2029 {
                scalars.append("\n")
                continue
            }
            scalars.append(scalar)
        }
        var result = String(scalars)
        if !keepNewlines {
            result = result
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        while let last = result.last, last.isWhitespace || last.isNewline { result.removeLast() }
        return result
    }
}

// MARK: - tmux

/// One row of `tmux list-panes -a -F TmuxPane.listFormat`.
public struct TmuxPane: Equatable, Sendable {
    public var serverPID: Int32
    public var paneID: String
    public var session: String
    public var windowIndex: Int
    public var paneIndex: Int
    public var command: String
    /// The pane's program asked for bracketed paste (`bracket_paste_flag`).
    public var bracketedPaste: Bool
    public var path: String

    /// Tab-separated, path last: a path is the only field likely to hold
    /// odd characters, and the parser splits at most 7 times.
    public static let listFormat = [
        "#{pid}", "#{pane_id}", "#{session_name}", "#{window_index}", "#{pane_index}",
        "#{pane_current_command}", "#{bracket_paste_flag}", "#{pane_current_path}",
    ].joined(separator: "\t")

    public init(
        serverPID: Int32, paneID: String, session: String, windowIndex: Int, paneIndex: Int,
        command: String, bracketedPaste: Bool, path: String
    ) {
        self.serverPID = serverPID
        self.paneID = paneID
        self.session = session
        self.windowIndex = windowIndex
        self.paneIndex = paneIndex
        self.command = command
        self.bracketedPaste = bracketedPaste
        self.path = path
    }

    /// Rows that don't parse are skipped.
    public static func parse(_ output: String) -> [TmuxPane] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 8,
                let server = Int32(fields[0]), fields[1].hasPrefix("%"),
                let window = Int(fields[3]), let pane = Int(fields[4])
            else { return nil }
            return TmuxPane(
                serverPID: server, paneID: fields[1], session: fields[2], windowIndex: window, paneIndex: pane,
                command: fields[5], bracketedPaste: fields[6] == "1", path: fields[7]
            )
        }
    }

    public var address: String { "\(session):\(windowIndex).\(paneIndex)" }

    public func target(app: AppRef?) -> SendTarget {
        let place = app?.name.map { " · \($0)" } ?? ""
        return SendTarget(
            kind: .tmux(paneID: paneID, serverPID: serverPID),
            title: "\(session) · \(command.isEmpty ? "shell" : command)",
            detail: "tmux \(address)\(place)",
            app: app
        )
    }
}

/// One row of `tmux list-clients -F TmuxClient.listFormat`: which terminal
/// shows which session.
public struct TmuxClient: Equatable, Sendable {
    public var pid: Int32
    public var session: String
    public var tty: String

    public static let listFormat = "#{client_pid}\t#{client_tty}\t#{session_name}"

    public init(pid: Int32, session: String, tty: String) {
        self.pid = pid
        self.session = session
        self.tty = tty
    }

    public static func parse(_ output: String) -> [TmuxClient] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3, let pid = Int32(fields[0]) else { return nil }
            return TmuxClient(pid: pid, session: fields[2], tty: fields[1])
        }
    }
}

/// Finds the app a process runs inside by walking up its parents (a tmux
/// client's parent chain ends at the terminal app). Pure, so it's tested
/// with a fake process table.
public enum HostApp {
    public static func resolve(
        pid: Int32, maxDepth: Int = 16, parent: (Int32) -> Int32?, app: (Int32) -> AppRef?
    ) -> AppRef? {
        var current = pid
        for _ in 0..<maxDepth {
            if let found = app(current) { return found }
            guard let next = parent(current), next > 1, next != current else { return nil }
            current = next
        }
        return nil
    }
}

// MARK: - iTerm2

/// The AppleScript Vox sends iTerm2. Only ever run while iTerm2 is already
/// running: `tell application id` would launch it otherwise.
public enum ITermScript {
    public static let bundleID = "com.googlecode.iterm2"

    /// One line per session: id, tty, name, tab-separated.
    public static let list = """
    tell application id "\(bundleID)"
        set out to ""
        repeat with w in windows
            repeat with t in tabs of w
                repeat with s in sessions of t
                    set out to out & (id of s) & tab & (tty of s) & tab & (name of s) & linefeed
                end repeat
            end repeat
        end repeat
        return out
    end tell
    """

    public struct Session: Equatable, Sendable {
        public var id: String
        public var tty: String
        public var name: String

        public init(id: String, tty: String, name: String) {
            self.id = id
            self.tty = tty
            self.name = name
        }

        public var target: SendTarget {
            SendTarget(
                kind: .iTerm(sessionID: id),
                title: name.isEmpty ? "iTerm2 session" : name,
                detail: "iTerm2 session",
                app: AppRef(bundleID: ITermScript.bundleID, name: "iTerm2")
            )
        }
    }

    public static func parseList(_ output: String) -> [Session] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3, !fields[0].isEmpty else { return nil }
            return Session(id: fields[0], tty: fields[1], name: fields[2].trimmingCharacters(in: .whitespaces))
        }
    }

    /// Types `text` into one session, with no Return (`newline no`), and
    /// returns "sent" or "missing". `text` must already be single-line
    /// (`TerminalText.prepare(_:keepNewlines: false)`): `write text` is typed
    /// input, not a bracketed paste.
    public static func write(sessionID: String, text: String) -> String {
        """
        tell application id "\(bundleID)"
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with s in sessions of t
                        if (id of s) is "\(escape(sessionID))" then
                            tell s to write text "\(escape(text))" newline no
                            return "sent"
                        end if
                    end repeat
                end repeat
            end repeat
            return "missing"
        end tell
        """
    }

    /// An AppleScript string literal's body: backslash and quote escaped,
    /// and anything that could break out of the literal (line breaks, other
    /// control characters) dropped.
    public static func escape(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F || scalar.value == 0x2028 || scalar.value == 0x2029 { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// Builds the "Send dictations to" list: tmux panes first, then iTerm2
/// sessions that aren't just showing a tmux client (that pane is already
/// listed, and writing through tmux keeps bracketed paste).
public enum SendTargetList {
    public static func build(
        panes: [TmuxPane], clients: [TmuxClient], iTermSessions: [ITermScript.Session], hostApp: (Int32) -> AppRef?
    ) -> [SendTarget] {
        var appForSession: [String: AppRef] = [:]
        for client in clients where appForSession[client.session] == nil {
            if let app = hostApp(client.pid) { appForSession[client.session] = app }
        }
        let tmuxTTYs = Set(clients.map(\.tty))
        let tmux = panes.map { $0.target(app: appForSession[$0.session]) }
        let iterm = iTermSessions.filter { !tmuxTTYs.contains($0.tty) }.map(\.target)
        return tmux + iterm
    }
}

// MARK: - Is a pinned target still there?

/// Whether a target still exists. A pin is dropped only on `.gone`: a
/// question that couldn't be answered (tmux or iTerm2 slow to reply,
/// Automation not allowed) is `.unknown`, and the pin stays. Dropping it
/// then would send the next dictation to the app in front, which is the
/// outcome pinning exists to prevent.
public enum TargetPresence: Equatable, Sendable {
    case present
    case gone
    case unknown

    /// From `tmux display-message -p -t <pane> "#{pid}\t#{pane_id}\t…"`.
    /// `status`/`out`/`err` are `nil` when tmux didn't run or timed out.
    /// - A reply naming another pane (tmux falls back to the current pane
    ///   for an id that's gone) or another server pid: `.gone`.
    /// - "can't find pane", or no server running at all: `.gone`.
    /// - Anything else that failed: `.unknown`.
    public static func tmux(status: Int32?, out: String, err: String, pane: String, serverPID: Int32) -> TargetPresence {
        guard let status else { return .unknown }
        if status == 0 {
            let fields = out.trimmingCharacters(in: .newlines).split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 2, let server = Int32(fields[0]) else { return .unknown }
            return fields[1] == pane && server == serverPID ? .present : .gone
        }
        let message = err.lowercased()
        let goneSigns = ["can't find pane", "can't find window", "can't find session", "no server running", "error connecting to"]
        return goneSigns.contains { message.contains($0) } ? .gone : .unknown
    }

    /// From iTerm2's session list (`ITermScript.list`). `listOutput` is
    /// `nil` when the script failed or timed out; `iTermRunning` false means
    /// every session has closed.
    public static func iTerm(iTermRunning: Bool, listOutput: String?, session: String) -> TargetPresence {
        guard iTermRunning else { return .gone }
        guard let listOutput else { return .unknown }
        return ITermScript.parseList(listOutput).contains { $0.id == session } ? .present : .gone
    }
}

extension SendPinPolicy {
    /// After listing targets: whether a pin missing from the list is dropped.
    /// Only a positive answer that it's gone does that.
    public static func clearsPin(presence: TargetPresence) -> Bool {
        presence == .gone
    }
}

// MARK: - Held dictations

/// Dictations that couldn't be sent, waiting for Copy, Send to… or
/// dismiss. Nothing is ever dropped by another event: a second failure
/// queues behind the first, and a send that finishes after the panel moved
/// on removes only the item it sent.
public struct HeldTextQueue: Equatable, Sendable {
    public struct Item: Equatable, Sendable, Identifiable {
        public let id: Int
        public let text: String
        public var reason: String
    }

    public private(set) var items: [Item] = []
    /// The item a Send to… is writing right now.
    public private(set) var sendingID: Int?
    private var nextID = 0

    public init() {}

    /// The oldest held item: the one the panel shows.
    public var current: Item? { items.first }
    public var isEmpty: Bool { items.isEmpty }
    /// Held behind the one shown.
    public var waitingCount: Int { max(items.count - 1, 0) }
    public var isSending: Bool { sendingID != nil }

    @discardableResult
    public mutating func hold(_ text: String, reason: String) -> Int {
        let id = nextID
        nextID += 1
        items.append(Item(id: id, text: text, reason: reason))
        return id
    }

    /// Starts sending the shown item; `nil` if a send is already running.
    public mutating func beginSend() -> Item? {
        guard sendingID == nil, let item = current else { return nil }
        sendingID = item.id
        return item
    }

    /// A send finished. Delivered: that item (and only that one) goes.
    /// Not delivered: it stays, with `reason`.
    public mutating func finishSend(id: Int, delivered: Bool, reason: String) {
        if sendingID == id { sendingID = nil }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if delivered {
            items.remove(at: index)
        } else {
            items[index].reason = reason
        }
    }

    /// Copy or dismiss. Refused for the item being sent, which finishSend
    /// settles.
    @discardableResult
    public mutating func remove(id: Int) -> Bool {
        guard sendingID != id, let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: index)
        return true
    }
}

/// Whether Vox may control iTerm2 (macOS Automation). Listing iTerm2
/// sessions needs it, and asking shows a system prompt, so Vox only asks
/// when the user picks iTerm2 in Send to, never when a menu opens.
public enum ITermAccess: Equatable, Sendable {
    case notRunning
    /// Not asked yet: listing would show the prompt.
    case notAsked
    case denied
    case granted

    /// From `AEDeterminePermissionToAutomateTarget`'s status.
    public static func from(status: Int32) -> ITermAccess {
        switch status {
        case 0: return .granted
        case -1744: return .notAsked    // errAEEventWouldRequireUserConsent
        case -1743: return .denied      // errAEEventNotPermitted
        case -600: return .notRunning   // procNotFound
        default: return .denied
        }
    }

    /// Whether a listing may run AppleScript against iTerm2.
    public var mayList: Bool { self == .granted }
}
