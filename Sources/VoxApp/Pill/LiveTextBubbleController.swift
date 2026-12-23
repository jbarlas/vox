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
    @Published var viewport = LiveBubbleLayout.Viewport.unbounded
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
    private var probe: NSHostingController<LiveBubbleRoot>?
    /// The pointer is over the card (not its shadow margin): a scrolling
    /// live bubble then takes the mouse (`BubbleMouse`).
    private var pointerOverCard = false
    /// Where the pointer was last seen, to re-check the card when the panel
    /// moves or resizes under a still pointer.
    private var lastPointer: NSPoint?
    /// Offscreen checks: use `PointerWatcher` even though the panel is never
    /// ordered in, so the checks see it start and stop.
    var watchesPointerInChecks = false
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
        probe = nil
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
        model.width = max(model.width, LiveBubbleLayout.width(for: content, edge: anchor.edge))
        let viewport = LiveBubbleLayout.viewport(
            for: content, width: model.width, hovered: model.hovered, pill: anchor.pill, edge: anchor.edge, in: anchor.visible
        )
        if viewport != model.viewport { model.viewport = viewport }
        withAnimation(.easeInOut(duration: 0.25)) { model.content = content }
        layout(panel, anchor: anchor)
        // Only the visible card takes the mouse, never its shadow margin,
        // so a click beside it reaches the app beneath; short live text
        // never does (never focus either: the panel can't become key).
        // The frame may have just changed under a still pointer.
        recheckPointer()
        updateMouse()
        if !wasVisible {
            panel.alphaValue = 0
            if ordersFront { panel.orderFrontRegardless() }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.16; panel.animator().alphaValue = 1 }
        }
    }

    private func updateMouse() {
        guard let panel else { return }
        let content = machine.content
        let scrolls = model.viewport.scrolls
        let watches = BubbleMouse.watchesPointer(content: content, scrolls: scrolls)
        if watches, ordersFront || watchesPointerInChecks {
            PointerWatcher.shared.watch(self) { [weak self] point in self?.pointerMoved(to: point) }
        } else {
            PointerWatcher.shared.stop(self)
            if !watches { pointerOverCard = false }
        }
        let takes = BubbleMouse.takesMouse(content: content, scrolls: scrolls, pointerOverCard: pointerOverCard)
        if panel.ignoresMouseEvents == takes { panel.ignoresMouseEvents = !takes }
        // The delivered bubble is held while the pointer is over its card
        // (not its margin): hover follows the same test as the mouse.
        if content.acceptsMouse, pointerOverCard != machine.isHovered { send(.hoverChanged(pointerOverCard)) }
    }

    private func recheckPointer() {
        guard let panel, let point = lastPointer else { return }
        pointerOverCard = Self.card(of: panel).contains(point)
    }

    private static func card(of panel: NSPanel) -> CGRect {
        panel.frame.insetBy(dx: LiveBubbleCard.shadowRoom, dy: LiveBubbleCard.shadowRoom)
    }

    /// From the watcher (pointer over other apps, or over the click-through
    /// bubble) and from the panel's own tracking area (pointer over it).
    private func pointerMoved(to point: NSPoint) {
        lastPointer = point
        guard let panel, machine.content.isVisible else { return }
        let over = Self.card(of: panel).contains(point)
        guard over != pointerOverCard else { return }
        pointerOverCard = over
        updateMouse()
    }

    /// Whether a scrolling live bubble takes the mouse now (for checks).
    var takesMouse: Bool { panel.map { !$0.ignoresMouseEvents } ?? false }

    /// Offscreen checks: where the pointer is.
    func simulatePointer(at point: NSPoint) { pointerMoved(to: point) }

    private func layout(_ panel: PillPanel, anchor: Anchor) {
        guard let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        // The card sits inside `shadowRoom` of transparent margin.
        let room = LiveBubbleCard.shadowRoom
        let outer = PillController.contentSize(of: hosting, probe: &probe)
        let card = CGSize(width: outer.width - 2 * room, height: outer.height - 2 * room)
        // `anchor.visible` is the pill's display's usable area
        // (`PillController.usableArea`), so the bubble stays on that screen.
        let frame = BubblePlacement.frame(size: card, pill: anchor.pill, edge: anchor.edge, in: anchor.visible)
        let placed = frame.insetBy(dx: -room, dy: -room)
        if placed != panel.frame { panel.setFrame(placed, display: true) }
    }

    private func makePanel() -> PillPanel {
        let panel = PillPanel.make(size: NSSize(width: 360, height: 60))
        panel.sharingType = hidesFromCapture ? .none : .readOnly
        let hosting = PillHostingView(rootView: LiveBubbleRoot(model: model))
        // Vox places the bubble; AppKit must not grow it off the screen.
        PillController.disableAutomaticResizing(hosting)
        // Entering or leaving the panel re-tests the card; hover and the
        // mouse follow from that (`updateMouse`).
        hosting.onHover = { [weak self] _ in self?.pointerMoved(to: NSEvent.mouseLocation) }
        // While it takes the mouse, the panel sees the pointer itself (the
        // global monitor doesn't), down to leaving the card for its margin.
        hosting.tracksMoves = true
        hosting.onMove = { [weak self] point in self?.pointerMoved(to: point) }
        panel.contentView = hosting
        self.hosting = hosting
        return panel
    }

    private func fadeOut() {
        guard let panel else { return }
        PointerWatcher.shared.stop(self)
        pointerOverCard = false
        lastPointer = nil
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

/// Text sizing for the bubble: its width, and the height of its text area
/// (`BubblePlacement.textViewport`: capped, then it scrolls).
enum LiveBubbleLayout {
    static let font = NSFont.systemFont(ofSize: 13)
    static let labelFont = Font.system(size: 11, weight: .medium)
    static let labelHeight: CGFloat = 14
    static let horizontalPadding: CGFloat = 14
    static let verticalPadding: CGFloat = 10
    static let rowSpacing: CGFloat = 4
    static let minWidth: CGFloat = 120
    static var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) }

    struct Viewport: Equatable {
        var height: CGFloat
        var scrolls: Bool
        static let unbounded = Viewport(height: .greatestFiniteMagnitude, scrolls: false)
    }

    static func text(of content: LiveBubbleContent) -> String {
        switch content {
        case .hidden: return ""
        case .live(let snapshot): return snapshot.text + " ▍"
        case .frozen(let snapshot): return snapshot.text
        case .transcribed(let value, _), .delivered(let value): return value
        }
    }

    static func width(for content: LiveBubbleContent, edge: PillPlacement.Edge) -> CGFloat {
        guard content.isVisible else { return minWidth }
        let natural = (text(of: content) as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 2 * horizontalPadding + 4
        return min(BubblePlacement.maxWidth(for: edge), max(minWidth, natural))
    }

    /// The text area for `content` in a card `width` wide beside `pill`.
    static func viewport(
        for content: LiveBubbleContent, width: CGFloat, hovered: Bool,
        pill: CGRect, edge: PillPlacement.Edge, in visible: CGRect
    ) -> Viewport {
        var textWidth = max(1, max(minWidth, width) - 2 * horizontalPadding)
        var chrome = 2 * verticalPadding
        switch content {
        case .transcribed(_, let smoothing): if smoothing { chrome += labelHeight + rowSpacing }
        case .delivered: if hovered { chrome += labelHeight + rowSpacing; textWidth -= 24 }
        default: break
        }
        let height = (text(of: content) as NSString).boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).height.rounded(.up) + 1
        let fit = BubblePlacement.textViewport(
            contentHeight: height, lineHeight: lineHeight, chrome: chrome, pill: pill, edge: edge, in: visible
        )
        return Viewport(height: fit.height, scrolls: fit.scrolls)
    }
}
