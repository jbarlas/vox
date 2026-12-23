import AppKit
import SwiftUI
import VoxKit

// "Send dictations to": a pinned terminal target, the menu bar control that
// sets it, and the panel that holds a dictation that couldn't be sent.

// MARK: - Menu bar

/// The popover's "Send to" row. Unpinned it's a menu of tmux panes and
/// iTerm2 sessions; pinned it says where dictations go, with Unpin.
struct SendToSection: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let pinned = state.sendTarget {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.right.square.fill")
                        .foregroundStyle(VoxTheme.accentText)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Sending to \(pinned.title)")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        if state.sendTargetUnconfirmed {
                            Text("Couldn't check it's still open. Still pinned.")
                                .font(.caption)
                                .foregroundStyle(VoxTheme.warningText)
                                .lineLimit(1)
                        } else {
                            Text(pinned.detail)
                                .font(.caption)
                                .foregroundStyle(VoxTheme.secondaryText)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    Button("Unpin") { state.sendTarget = nil }
                        .voxLink()
                        .font(.caption)
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack {
                    Text("Send to")
                    Spacer()
                    SendTargetMenu(state: state, title: "The app in front") { state.sendTarget = $0 }
                        .fixedSize()
                }
            }
        }
        .task { await state.refreshSendTargets() }
    }
}

/// A menu of the terminals Vox can send to. `pick` gets the chosen one.
struct SendTargetMenu: View {
    @ObservedObject var state: AppState
    let title: String
    var showsAppInFront = true
    let pick: (SendTarget?) -> Void

    var body: some View {
        Menu {
            if showsAppInFront {
                Button("The app in front") { pick(nil) }
                Divider()
            }
            if state.sendTargets.isEmpty {
                Text(state.listingSendTargets ? "Looking for terminals…" : "No tmux panes or iTerm2 sessions")
            }
            // Listing iTerm2 needs permission to control it; macOS asks
            // only when the user picks this, never when the menu opens.
            switch state.iTermAccess {
            case .notAsked:
                Button("iTerm2 sessions…") { Task { await state.requestITermAccess() } }
            case .denied:
                Text("iTerm2: allow Vox in System Settings › Privacy & Security › Automation")
            case .granted, .notRunning:
                EmptyView()
            }
            ForEach(state.sendTargets) { target in
                Button {
                    pick(target)
                } label: {
                    Text(target.title)
                    Text(target.detail)
                }
            }
            Divider()
            Button("Refresh") { Task { await state.refreshSendTargets() } }
        } label: {
            Text(title).lineLimit(1)
        }
        .voxMenuText()
        .accessibilityLabel("Send dictations to")
    }
}

// MARK: - Held dictation

/// What the panel shows: the oldest held dictation, and how many wait
/// behind it. Observed, so a retry can update the reason.
@MainActor
final class SendFallbackModel: ObservableObject {
    @Published var queue = HeldTextQueue()

    var text: String { queue.current?.text ?? "" }
    var reason: String { queue.current?.reason ?? "" }
    var sending: Bool { queue.isSending }
}

/// Dictations that couldn't be delivered to their pinned terminal, with
/// Copy and Send to…. Each stays until it's copied, sent or dismissed: the
/// text must never be lost, so a second failure queues behind the first
/// (`HeldTextQueue`) and nothing else (a new dictation, a send finishing
/// late) removes one. A borderless, non-activating panel that can't become
/// key, so clicking it never takes focus from the app in front. Hidden
/// from screen capture like the live text bubble, unless the user opts in
/// (`feedback.show_text_in_screen_capture`).
@MainActor
final class SendFallbackController {
    weak var state: AppState?
    let model = SendFallbackModel()
    private(set) var panel: NSPanel?

    /// Keeps held text out of screen captures (`sharingType = .none`).
    var hidesFromCapture = true {
        didSet {
            guard hidesFromCapture != oldValue, let panel else { return }
            if hidesFromCapture {
                panel.sharingType = .none
            } else {
                // AppKit won't take a window back out of `.none`, so the
                // opt-in gets a new panel, in the same place if it's showing.
                let visible = panel.isVisible
                let frame = panel.frame
                panel.orderOut(nil)
                self.panel = nil
                if visible {
                    let fresh = makePanel()
                    self.panel = fresh
                    fresh.setFrame(frame, display: false)
                    fresh.orderFrontRegardless()
                }
            }
        }
    }

    func show(text: String, reason: String) {
        model.queue.hold(text, reason: reason)
        present()
    }

    private func present() {
        guard !model.queue.isEmpty else {
            panel?.orderOut(nil)
            return
        }
        let panel = preparedPanel()
        if !panel.isVisible {
            position(panel)
            panel.orderFrontRegardless()
        }
    }

    /// Dismisses the item shown; the next one, if any, takes its place.
    func dismiss() {
        if let item = model.queue.current { model.queue.remove(id: item.id) }
        present()
    }

    func copy() {
        guard let item = model.queue.current, !model.queue.isSending else { return }
        state?.copyToClipboard(item.text)
        model.queue.remove(id: item.id)
        present()
    }

    func send(to target: SendTarget) {
        guard let state, let item = model.queue.beginSend() else { return }
        Task { @MainActor in
            let outcome = await state.sendHeld(item.text, to: target)
            let delivered = outcome == .sent || outcome == .nothingToSend
            model.queue.finishSend(id: item.id, delivered: delivered, reason: AppState.notSentReason(outcome, target: target))
            present()
        }
    }

    /// The panel, built if needed but not shown (the offscreen check reads
    /// its capture setting this way).
    func preparedPanel() -> NSPanel {
        if let panel { return panel }
        let panel = makePanel()
        self.panel = panel
        return panel
    }

    private func makePanel() -> NSPanel {
        let panel = NonKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.size.width, height: Self.size.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.sharingType = hidesFromCapture ? .none : .readOnly
        if let state {
            let host = FirstMouseHostingView(rootView: SendFallbackView(model: model, state: state, controller: self))
            host.frame = NSRect(origin: .zero, size: Self.size)
            panel.contentView = host
        }
        return panel
    }

    static let size = NSSize(width: 400, height: 170)

    /// Bottom centre of the screen under the pointer, clear of the Dock.
    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.midX - Self.size.width / 2, y: visible.minY + 24))
    }
}

/// Never becomes key, so a click on it leaves the app in front focused.
private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// One click acts, even though Vox isn't the active app.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct SendFallbackView: View {
    @ObservedObject var model: SendFallbackModel
    @ObservedObject var state: AppState
    var controller: SendFallbackController?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Text(model.text)
                        .font(.system(size: 13))
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button {
                        controller?.dismiss()
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .help("Dismiss. The text is still in History unless this app keeps none.")
                    .disabled(model.sending)
                    .accessibilityLabel("Dismiss")
                }
                Text(model.reason)
                    .font(.system(size: 11))
                    .foregroundStyle(VoxTheme.warningText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    if model.queue.waitingCount > 0 {
                        Text("\(model.queue.waitingCount) more held")
                            .font(.system(size: 11))
                            .foregroundStyle(VoxTheme.secondaryText)
                    }
                    Spacer()
                    SendTargetMenu(state: state, title: model.sending ? "Sending…" : "Send to…", showsAppInFront: false) { target in
                        if let target { controller?.send(to: target) }
                    }
                    .fixedSize()
                    .disabled(model.sending)
                    Button("Copy") { controller?.copy() }
                        .voxLink()
                        .disabled(model.sending)
                }
                .font(.system(size: 12.5, weight: .semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 360, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 10, y: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08), lineWidth: 0.5)
            )
        }
        .frame(width: SendFallbackController.size.width, height: SendFallbackController.size.height)
        .task { await state.refreshSendTargets() }
    }
}
