import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import VoxKit

/// Delivers a finished transcript to wherever the caller wants it.
///
/// The `json` destination is the agent-facing one and is deliberately the only
/// destination that requires no permissions and no GUI.
public struct OutputRouter {
    /// What to do with the clipboard contents an `autoPaste` replaced.
    public enum ClipboardRestore: Sendable {
        case never
        /// Put them back after `delay` on the main queue (the app).
        case afterDelay(TimeInterval)
        /// Wait `delay`, then put them back before returning (the CLI, which
        /// exits right after delivering).
        case blocking(TimeInterval)

        public static let pasteSettleDelay = ClipboardRestorePolicy.settleDelay
    }

    private let history: SessionHistory?
    private let insights: InsightsRecorder?
    /// Gets each entry's audio; it keeps it only if `output.keep_recordings`
    /// is on (on disk) for that app.
    private let recordings: RecordingKeeper?

    public init(history: SessionHistory? = nil, insights: InsightsRecorder? = nil, recordings: RecordingKeeper? = nil) {
        self.history = history
        self.insights = insights
        self.recordings = recordings
    }

    /// - Parameters:
    ///   - app: the app the dictation is for (`DictationTarget`), the same
    ///     one its mode came from: for Insights, the per-app "don't keep in
    ///     session history" rule, and the recording.
    ///   - source: where the dictation was started from.
    ///   - audio: the captured audio, kept under the history entry's id when
    ///     `recordings` is set and the entry went into history.
    /// - Returns: whether the dictation went into history (and under which
    ///   id), and what a `stdout`/`json` destination prints.
    @discardableResult
    public func deliver(
        result: RecordResult,
        destination: OutputConfig.Destination,
        pretty: Bool = false,
        restoreClipboard: ClipboardRestore = .never,
        app: AppRef? = nil,
        source: InsightsSource? = nil,
        audio: PCMAudio? = nil
    ) throws -> DeliveryReceipt {
        let entry = SessionEntry(result: result)
        var persisted = false
        if let history, insights?.keepsSessionHistory(app: app) ?? true {
            // Best-effort: losing the session log must never fail a dictation.
            // The recording and the words sidecar are filed under the entry,
            // so only an entry that was actually written gets them: an app
            // excluded from history keeps neither. The sidecar is written
            // inside the append's lock (no text in it, ~8 bytes a word).
            let words = result.words != nil || result.prompt != nil
                ? WordsSidecar(raw: result.rawTranscript, words: result.words ?? [], prompt: result.prompt)
                : nil
            persisted = (try? history.append(entry, words: words)) != nil
            if persisted, let recordings, let audio {
                recordings.keep(audio, id: entry.id, bundleID: app?.bundleID)
            }
        }
        let receipt = { (output: String?) in DeliveryReceipt(entryID: entry.id, persisted: persisted, output: output) }
        // Same id as the history entry, which is how the analysis pass finds
        // the transcript later. Best-effort, like history. A recording too
        // short to transcribe was a misclick, not a session.
        if result.skipReason != .tooShort {
            insights?.record(result: result, id: entry.id, app: app, source: source)
        }

        // Nothing to deliver (a misclick, or no speech): never overwrite the
        // clipboard with an empty string or send ⌘V.
        if !DictationGate.delivers(result.transcript), destination == .clipboard || destination == .autoPaste {
            return receipt(nil)
        }

        switch destination {
        case .clipboard:
            try copyToClipboard(result.transcript)
            return receipt(nil)
        case .autoPaste:
            // Only read the old contents when they'll be put back: taking a
            // snapshot makes the owning app render every lazy representation.
            let target = NSWorkspace.shared.frontmostApplication
            let previous = Self.restorableSnapshot(for: restoreClipboard)
            let text = TerminalPasteSafety.prepare(result.transcript, forBundleID: target?.bundleIdentifier)
            try copyToClipboard(text, transient: previous != nil)
            let ours = NSPasteboard.general.changeCount
            // On failure the transcript stays on the clipboard, which is the
            // useful fallback, so nothing is restored.
            try OutputRouter.paste()
            guard let previous else { return receipt(nil) }
            let pastedInto = target?.processIdentifier
            let restore = {
                let decision = ClipboardRestorePolicy.decideAtRestore(
                    pastedInto: pastedInto,
                    frontmostNow: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    voxPID: ProcessInfo.processInfo.processIdentifier
                )
                guard decision == .restore else { return }
                previous.restore(to: .general, ifChangeCountIs: ours)
            }
            switch restoreClipboard {
            case .never:
                break
            case .afterDelay(let delay):
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: restore)
            case .blocking(let delay):
                Thread.sleep(forTimeInterval: delay)
                restore()
            }
            return receipt(nil)
        case .stdout:
            return receipt(result.transcript)
        case .json:
            return receipt(try VoxJSON.string(RecordEnvelope(result: result), pretty: pretty))
        case .none:
            return receipt(nil)
        }
    }

    /// `nil` when restoring is off or `ClipboardRestorePolicy` says not to
    /// (a password manager's concealed item, a remote-desktop target).
    private static func restorableSnapshot(for restore: ClipboardRestore) -> PasteboardSnapshot? {
        if case .never = restore { return nil }
        let pasteboard = NSPasteboard.general
        // Every item: a password manager may mark only one of several items.
        var types = Set((pasteboard.types ?? []).map(\.rawValue))
        for item in pasteboard.pasteboardItems ?? [] {
            types.formUnion(item.types.map(\.rawValue))
        }
        let decision = ClipboardRestorePolicy.decide(
            previousTypes: types,
            frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        )
        guard decision == .restore else { return nil }
        return PasteboardSnapshot(pasteboard)
    }

    /// `transient` marks the transcript with `org.nspasteboard.TransientType`
    /// so clipboard managers skip it: used when it is about to be replaced
    /// by the restored clipboard.
    public func copyToClipboard(_ text: String, transient: Bool = false) throws {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if transient {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardRestorePolicy.transientMarker))
        }
        guard pasteboard.writeObjects([item]) else {
            throw VoxError(code: .output, message: "Could not write the transcript to the clipboard")
        }
    }

    /// True when the process may post synthetic events. Auto-paste is the only
    /// feature that needs this, so it is checked lazily rather than at launch.
    public static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    /// Sends Command-V to the frontmost app.
    ///
    /// Typing the transcript as synthetic unicode events was the alternative;
    /// Command-V is used instead because it is atomic (no per-character races
    /// with autocomplete) and every text surface honours it.
    public static func paste() throws {
        guard hasAccessibilityPermission else {
            throw VoxError(
                code: .permission,
                message: "Auto-paste needs Accessibility permission",
                detail: "Grant it in System Settings → Privacy & Security → Accessibility, then try again."
            )
        }
        guard let source = CGEventSource(stateID: .combinedSessionState) else {
            throw VoxError(code: .output, message: "Could not create an event source for auto-paste")
        }
        // 9 is the virtual key code for "v".
        let keyCode: CGKeyCode = 9
        guard
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else {
            throw VoxError(code: .output, message: "Could not synthesize the paste keystroke")
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    /// Asks for Accessibility access and opens System Settings at the
    /// Accessibility pane.
    ///
    /// The prompt alone isn't enough: macOS shows it only while Vox has no
    /// entry in the list. With an entry that is switched off, or stale because
    /// a rebuild's signature no longer matches what macOS stored, the call
    /// returns silently and nothing appears — so the pane is opened too.
    public static func promptForAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        guard !AXIsProcessTrustedWithOptions(options as CFDictionary) else { return }
        NSWorkspace.shared.open(PermissionSettingsPane.accessibility.settingsURL)
    }
}

/// Every item and type on a pasteboard, so it can be put back after Vox
/// borrows the clipboard to paste a transcript.
struct PasteboardSnapshot {
    /// Per item, its types in the order the owner declared them — the
    /// first is its preferred representation, so order matters on restore.
    private let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]

    init(_ pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type: type, data: $0) }
            }
        }
    }

    /// Only if nothing else has written to the pasteboard since Vox did
    /// (`changeCount` still matches): never clobber something the user
    /// copied in the meantime.
    func restore(to pasteboard: NSPasteboard, ifChangeCountIs expected: Int) {
        guard pasteboard.changeCount == expected else { return }
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { types -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for entry in types { item.setData(entry.data, forType: entry.type) }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}
