import AppKit
import SwiftUI
import VoxKit

@MainActor
final class LiveBubbleModel: ObservableObject {
    @Published var content: LiveBubbleContent = .hidden
    @Published var edge: PillPlacement.Edge = .bottom
    @Published var hovered = false
    /// The bubble never narrows while it is up, so live text doesn't jitter
    /// sideways as words come and go.
    @Published var width: CGFloat = 0
    var copy: () -> Void = {}
    var close: () -> Void = {}
}

/// The text bubble anchored to the pill, or to the HUD capsule when the pill
/// is off (DESIGN.md §7b). A separate panel from the pill: click-through
/// while it shows live text, and only after the paste does it take the mouse
/// (hover to hold, Copy, ×) — never key focus, and it never activates Vox.
@MainActor
final class LiveTextBubbleController {
    typealias Anchor = (pill: CGRect, edge: PillPlacement.Edge, visible: CGRect)

    let model = LiveBubbleModel()
    private var machine = LiveBubbleStateMachine()
    private let anchorProvider: () -> Anchor?
    private let ordersFront: Bool
    private(set) var panel: PillPanel?
    private var hosting: PillHostingView<LiveBubbleRoot>?
    /// Taken once when the bubble appears (DESIGN.md §7b): the bubble then
    /// grows away from the pill, and the text next to it never jumps.
    private var anchor: Anchor?
    private var dismissTask: Task<Void, Never>?
    /// Keeps dictated text out of screen captures (`sharingType = .none`).
    /// On unless the user opts in to showing it (`feedback.show_text_in_screen_capture`).
    var hidesFromCapture = true {
        didSet {
            guard hidesFromCapture != oldValue, let panel else { return }
            if hidesFromCapture {
                panel.sharingType = .none
            } else {
                // AppKit won't take a window back out of `.none` (it reads
                // back `.none` after `.readOnly`), so the opt-in gets a new
                // panel: now if the bubble is hidden, else when it next shows.
                rebuildPanel = true
                if !panel.isVisible { dropPanel() }
            }
        }
    }
    private var rebuildPanel = false

    private func dropPanel() {
        panel?.orderOut(nil)
        panel = nil
        hosting = nil
        rebuildPanel = false
    }

    init(ordersFront: Bool = true, anchor: @escaping () -> Anchor?) {
        self.ordersFront = ordersFront
        self.anchorProvider = anchor
        model.copy = { [weak self] in self?.copyText() }
        model.close = { [weak self] in self?.send(.close) }
    }

    var content: LiveBubbleContent { machine.content }

    func send(_ event: LiveBubbleEvent) {
        let wasVisible = machine.content.isVisible
        let effect = machine.send(event)
        if case .began = event { anchor = nil }
        apply(wasVisible: wasVisible)
        if case .scheduleDismiss(let delay, let generation) = effect {
            dismissTask?.cancel()
            dismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.send(.dismissed(generation: generation))
            }
        }
    }

    private func apply(wasVisible: Bool) {
        let content = machine.content
        model.hovered = machine.isHovered
        guard content.isVisible else {
            dismissTask?.cancel()
            if wasVisible { fadeOut() }
            return
        }
        if !wasVisible || anchor == nil {
            anchor = anchorProvider()
            model.width = 0
        }
        guard let anchor else { return }
        model.edge = anchor.edge
        if !wasVisible, rebuildPanel { dropPanel() }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.ignoresMouseEvents = !content.acceptsMouse
        model.width = max(model.width, LiveBubbleLayout.width(for: content, edge: anchor.edge))
        withAnimation(.easeInOut(duration: 0.25)) { model.content = content }
        layout(panel, anchor: anchor)
        if !wasVisible {
            panel.alphaValue = 0
            if ordersFront { panel.orderFrontRegardless() }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.16; panel.animator().alphaValue = 1 }
        }
    }

    private func layout(_ panel: PillPanel, anchor: Anchor) {
        guard let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        // The card sits inside `shadowRoom` of transparent margin.
        let room = LiveBubbleCard.shadowRoom
        let outer = hosting.fittingSize
        let card = CGSize(width: outer.width - 2 * room, height: outer.height - 2 * room)
        let frame = BubblePlacement.frame(size: card, pill: anchor.pill, edge: anchor.edge, in: anchor.visible)
        panel.setFrame(frame.insetBy(dx: -room, dy: -room), display: true)
    }

    private func makePanel() -> PillPanel {
        let panel = PillPanel.make(size: NSSize(width: 360, height: 60))
        panel.sharingType = hidesFromCapture ? .none : .readOnly
        let hosting = PillHostingView(rootView: LiveBubbleRoot(model: model))
        hosting.onHover = { [weak self] hovered in
            guard let self, self.machine.content.acceptsMouse else { return }
            self.send(.hoverChanged(hovered))
        }
        panel.contentView = hosting
        self.hosting = hosting
        return panel
    }

    private func fadeOut() {
        guard let panel else { return }
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.machine.content.isVisible else { return }
                panel.orderOut(nil)
                self.model.content = .hidden
            }
        }
    }

    private func copyText() {
        guard case .delivered(let text) = machine.content else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        send(.close)
    }
}

/// Text fitting for the bubble: widths, and head truncation ("…review to
/// Thursday") so the newest words, next to the cursor, always show.
enum LiveBubbleLayout {
    static let font = NSFont.systemFont(ofSize: 13)
    static let horizontalPadding: CGFloat = 14
    static let minWidth: CGFloat = 120

    static func width(for content: LiveBubbleContent, edge: PillPlacement.Edge) -> CGFloat {
        let maxWidth = BubblePlacement.maxWidth(for: edge)
        let text: String
        switch content {
        case .hidden: return minWidth
        case .live(let snapshot), .frozen(let snapshot): text = snapshot.text + " ▍"
        case .transcribed(let value, _), .delivered(let value): text = value
        }
        let natural = (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 2 * horizontalPadding + 4
        return min(maxWidth, max(minWidth, natural))
    }

    /// Drops whole words from the front until `text` fits in `lines` lines
    /// `width` wide, prefixing "…". `suffix` (the cursor) is measured too.
    static func headTruncated(_ text: String, width: CGFloat, lines: Int, suffix: String = "") -> (text: String, dropped: Int) {
        let words = text.split(separator: " ").map(String.init)
        let available = max(1, width - 2 * horizontalPadding)
        let maxHeight = ceil(font.ascender - font.descender + font.leading) * CGFloat(lines) + 1
        func fits(_ candidate: String) -> Bool {
            let rect = (candidate as NSString).boundingRect(
                with: NSSize(width: available, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            )
            return rect.height <= maxHeight
        }
        if fits(text + suffix) { return (text, 0) }
        var low = 1
        var high = max(1, words.count - 1)
        while low < high {
            let mid = (low + high) / 2
            if fits("…" + words.dropFirst(mid).joined(separator: " ") + suffix) { high = mid } else { low = mid + 1 }
        }
        return ("…" + words.dropFirst(low).joined(separator: " "), low)
    }
}
