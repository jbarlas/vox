import AppKit
import Combine
import SwiftUI
import VoxKit

/// What the pill's buttons and menu ask the app to do. `AppState` is the real
/// one; `--check-pill-presence` records the calls.
///
/// Nothing in the pill or bubble code activates Vox or changes its
/// activation policy: Open Vox and Settings… go through the host, which
/// hands them to the window controller, the one place allowed to.
@MainActor
protocol PillHost: AnyObject {
    func pillStartOrStop()
    func pillHide()
    func pillOpenVox()
    func pillOpenSettings()
}

/// A panel that can never take keyboard focus or become main: clicking it
/// leaves the caret, and the active app, where they were.
final class PillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The flags both the pill and the text bubble share (DESIGN.md §7a).
    static func make(size: NSSize) -> PillPanel {
        let panel = PillPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        // Every Space, over full-screen apps, out of Mission Control and ⌘`.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        return panel
    }
}

/// The pill's hosting view: one click acts even though Vox isn't the active
/// app (`acceptsFirstMouse`), hover is tracked whatever app is active, and a
/// right-click shows the pill's menu.
final class PillHostingView<Content: View>: NSHostingView<Content> {
    var onHover: ((Bool) -> Void)?
    /// Pointer moves inside the view (with `tracksMoves`).
    var onMove: ((NSPoint) -> Void)?
    var tracksMoves = false
    var contextMenu: (() -> NSMenu?)?
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: NSTrackingArea.Options([.mouseEnteredAndExited, .activeAlways, .inVisibleRect]).union(tracksMoves ? .mouseMoved : []),
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHover?(false)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onMove?(NSEvent.mouseLocation)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?() ?? super.menu(for: event)
    }
}

/// What the pill view observes.
@MainActor
final class PillModel: ObservableObject {
    @Published var phase: HUDPhase = .hidden
    @Published var locked = false
    @Published var vertical = false
    /// Drawn grown (style A's hover: 64×22 pt with the logo wave). Set
    /// from `PillHoverMachine`, never straight from the tracking area.
    @Published var hovered = false
    /// The pointer is within `PillProximity.nearDistance`: the hairline brightens.
    @Published var near = false
    let meter = MeterBox()
    var actions = PillActions()
}

struct PillActions {
    var startOrStop: () -> Void = {}
    var hide: () -> Void = {}
    var dragChanged: () -> Void = {}
    var dragEnded: () -> Void = {}
}

/// The persistent Vox pill (DESIGN.md §7a): off by default; when on, always
/// on screen and it *is* the HUD. Phases come in as the same `HUDEvent`s
/// the capsule HUD gets and run through their own `HUDStateMachine`; when
/// that machine goes back to hidden, the pill shrinks back to idle.
@MainActor
final class PillController {
    /// Room around the pill for its shadow; the panel is the pill plus this.
    static let shadowPadding: CGFloat = 12
    static let positionsKey = "VoxPill.positions"
    static let displayKey = "VoxPill.display"

    let model = PillModel()
    private weak var host: PillHost?
    private let defaults: UserDefaults
    /// False for the offscreen check: the panel is built but never ordered in.
    private let ordersFront: Bool
    private var machine = HUDStateMachine()
    private var dismissTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []
    private(set) var panel: PillPanel?
    private var hosting: PillHostingView<PillRootView>?
    private(set) var isEnabled = false
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    /// The pill's body (no shadow padding) as Vox last placed it. Resizes
    /// start from this, not from the panel's frame, which AppKit may have
    /// moved; that is how a hovered pill once grew off the screen.
    private var resting: CGRect?
    /// Style A's hover timing: the 60 ms intent and the 400 ms leave grace.
    private var hover = PillHoverMachine()
    private var hoverTimer: Task<Void, Never>?
    /// Measures the content (`contentSize`), made once.
    private var probe: NSHostingController<PillRootView>?
    /// The pointer is watched (`PointerWatcher`) only while the hairline
    /// is collapsed, for the 80 pt brightening.
    private var watchesPointer: Bool { isEnabled && (ordersFront || watchesPointerInChecks) }
    /// Offscreen checks: use `PointerWatcher` though the panel is never
    /// ordered in, so the checks see it start and stop.
    var watchesPointerInChecks = false

    init(host: PillHost, defaults: UserDefaults = .standard, ordersFront: Bool = true) {
        self.host = host
        self.defaults = defaults
        self.ordersFront = ordersFront
        model.actions = PillActions(
            startOrStop: { [weak self] in self?.host?.pillStartOrStop() },
            hide: { [weak self] in self?.host?.pillHide() },
            dragChanged: { [weak self] in self?.dragChanged() },
            dragEnded: { [weak self] in self?.dragEnded() }
        )
        // Size follows content: idle, hover and every HUD phase.
        Publishers.CombineLatest4(model.$phase, model.$locked, model.$vertical, model.$hovered)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.fitToContent() }
            .store(in: &cancellables)
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reassert(reposition: false) }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reassert(reposition: true) }
        })
    }

    // MARK: - On / off

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled {
            let panel = self.panel ?? makePanel()
            self.panel = panel
            place(panel)
            if ordersFront { panel.orderFrontRegardless() }
            updatePointerWatch()
        } else {
            dismissTask?.cancel()
            machine.send(.cancelled)
            model.phase = .hidden
            PointerWatcher.shared.stop(self)
            hoverTimer?.cancel()
            hover = PillHoverMachine()
            model.hovered = false
            model.near = false
            panel?.orderOut(nil)
        }
    }

    // MARK: - HUD events

    func begin() { send(.began) }

    func send(_ event: HUDEvent) {
        let previous = machine.phase
        let effect = machine.send(event)
        if model.locked != machine.isLocked { model.locked = machine.isLocked }
        guard machine.phase != previous || effect != .none else { return }
        if case .recording = machine.phase { model.meter.meter.reset() }
        model.phase = machine.phase
        sendHover(.phaseChanged(idle: machine.phase == .hidden))
        dismissTask?.cancel()
        dismissTask = nil
        if let delay = HUDStateMachine.autoDismissDelay(for: machine.phase) {
            let generation = machine.generation
            dismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.send(.dismissed(generation: generation))
            }
        }
    }

    func update(levelDB: Double) {
        model.meter.meter.ingest(db: levelDB)
    }

    /// The pill's own rect (without its shadow padding), its nearest edge,
    /// and its display's visible frame: where the text bubble anchors.
    func anchor() -> (pill: CGRect, edge: PillPlacement.Edge, visible: CGRect)? {
        guard isEnabled, let panel else { return nil }
        let pill = resting ?? body(of: panel)
        guard let screen = Self.screen(for: pill) else { return nil }
        let usable = Self.usableArea(of: screen)
        return (pill, PillPlacement.nearestEdge(of: pill, in: usable), usable)
    }

    // MARK: - Window

    private func makePanel() -> PillPanel {
        let panel = PillPanel.make(size: NSSize(width: 92, height: 38))
        panel.ignoresMouseEvents = false
        let hosting = PillHostingView(rootView: PillRootView(model: model))
        Self.disableAutomaticResizing(hosting)
        hosting.onHover = { [weak self] hovered in self?.hoverChanged(hovered) }
        hosting.contextMenu = { [weak self] in self?.makeMenu() }
        panel.contentView = hosting
        self.hosting = hosting
        return panel
    }

    private func hoverChanged(_ inside: Bool) {
        // A dragging pill keeps its size; the drop syncs the pointer.
        guard dragStart == nil else { return }
        sendHover(inside ? .pointerEntered : .pointerExited)
    }

    /// Runs `PillHoverMachine` and the timer it asks for, and draws the result.
    func sendHover(_ event: PillHoverEvent) {
        let effect = hover.send(event)
        if case .schedule(let delay, let timer, let generation) = effect {
            hoverTimer?.cancel()
            hoverTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.sendHover(timer == .intent ? .intentElapsed(generation: generation) : .graceElapsed(generation: generation))
            }
        }
        let expanded = hover.state.isExpanded
        if model.hovered != expanded { model.hovered = expanded }
        // Inside the pill is near it, whatever the watcher last saw.
        if hover.pointerInside, !model.near { model.near = true }
        updatePointerWatch()
    }

    private func updatePointerWatch() {
        if watchesPointer, PillProximity.watchesPointer(hover.state) {
            PointerWatcher.shared.watch(self) { [weak self] point in self?.pointerMoved(to: point) }
        } else {
            PointerWatcher.shared.stop(self)
        }
    }

    var hoverState: PillHoverState { hover.state }

    private func pointerMoved(to point: NSPoint = NSEvent.mouseLocation) {
        guard let panel else { return }
        let near = hover.pointerInside || PillProximity.isNear(point, to: resting ?? body(of: panel))
        if model.near != near { model.near = near }
    }

    /// The menu a right-click shows. Its actions go to the host.
    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, selector) in [("Hide Vox pill", #selector(MenuTarget.hide)), ("Open Vox", #selector(MenuTarget.open)), ("Settings…", #selector(MenuTarget.settings))] {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = menuTarget
            menu.addItem(item)
            if title == "Hide Vox pill" { menu.addItem(.separator()) }
        }
        return menu
    }

    private lazy var menuTarget = MenuTarget(controller: self)

    final class MenuTarget: NSObject {
        weak var controller: PillController?
        init(controller: PillController) { self.controller = controller }
        @MainActor @objc func hide() { controller?.host?.pillHide() }
        @MainActor @objc func open() { controller?.host?.pillOpenVox() }
        @MainActor @objc func settings() { controller?.host?.pillOpenSettings() }
    }

    /// Resizes the panel to the content, keeping the side that faces the
    /// pill's edge in place, and always inside the usable area of the
    /// pill's own display: expanding inward at an edge or corner.
    private func fitToContent() {
        guard let panel, let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        let outer = contentSize()
        guard outer.width > 0, outer.height > 0 else { return }
        let size = CGSize(width: outer.width - 2 * Self.shadowPadding, height: outer.height - 2 * Self.shadowPadding)
        let from = resting ?? body(of: panel)
        guard let screen = Self.screen(for: from) else { return }
        setBody(PillPlacement.resize(from, to: size, in: Self.usableArea(of: screen)), of: panel)
    }

    /// Clamps the pill back inside its display, as it is (Space change).
    private func reclamp() {
        guard let panel else { return }
        fitToContent()
        if resting == nil { place(panel) }
    }

    private func body(of panel: NSPanel) -> CGRect {
        panel.frame.insetBy(dx: Self.shadowPadding, dy: Self.shadowPadding)
    }

    private func setBody(_ body: CGRect, of panel: NSPanel, display: Bool = true) {
        resting = body
        let frame = body.insetBy(dx: -Self.shadowPadding, dy: -Self.shadowPadding)
        if frame != panel.frame { panel.setFrame(frame, display: display) }
    }

    /// Without this, NSHostingView resizes the panel itself when the SwiftUI
    /// content changes size, from the panel's bottom-left corner: a pill on
    /// a right or top edge then grows off the screen before Vox can place
    /// it. Vox sizes the panel (`fitToContent`); `fitToContent` also starts
    /// from `resting`, so on macOS before 13.3 the result is the same.
    static func disableAutomaticResizing<Content: View>(_ hosting: NSHostingView<Content>) {
        if #available(macOS 13.3, *) { hosting.sizingOptions = [] }
    }

    private func contentSize() -> CGSize {
        guard let hosting else { return .zero }
        return Self.contentSize(of: hosting, probe: &probe)
    }

    /// The SwiftUI content's own size. With automatic resizing off, the
    /// hosting view's `fittingSize` is zero, so the same root view (it
    /// shares the model) is measured in a probe controller, made once per
    /// panel and kept in `probe`.
    static func contentSize<Content: View>(of hosting: NSHostingView<Content>, probe: inout NSHostingController<Content>?) -> CGSize {
        if #available(macOS 13.3, *) {
            let controller: NSHostingController<Content>
            if let probe {
                controller = probe
                controller.rootView = hosting.rootView
            } else {
                controller = NSHostingController(rootView: hosting.rootView)
                probe = controller
            }
            // A kept probe gets the model's changes on its own update pass;
            // flush it so the size is for the current state, not the last.
            controller.view.needsLayout = true
            controller.view.layoutSubtreeIfNeeded()
            return controller.sizeThatFits(in: CGSize(width: 100_000, height: 100_000))
        }
        return hosting.fittingSize
    }

    // MARK: - Placement

    /// Where the pill may sit on `screen`: its visible frame, clear of the
    /// menu bar, the Dock and a notch's camera housing.
    static func usableArea(of screen: NSScreen) -> CGRect {
        PillPlacement.usableArea(visible: screen.visibleFrame, screen: screen.frame, safeAreaTop: screen.safeAreaInsets.top)
    }

    /// The display a pill rect belongs to (`PillPlacement.displayIndex`).
    static func screen(for rect: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        return PillPlacement.displayIndex(for: rect, in: screens.map(\.frame)).map { screens[$0] } ?? NSScreen.main
    }

    static func key(for screen: NSScreen) -> String {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        return PillPlacement.displayKey(id: id, name: screen.localizedName)
    }

    /// The pill's display (the one it was last left on, if it is still
    /// connected; otherwise the one under the pointer) and its spot there.
    private func place(_ panel: PillPanel) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let remembered = defaults.string(forKey: Self.displayKey)
        let screen = screens.first { Self.key(for: $0) == remembered }
            ?? HUDPlacement.screenIndex(containing: NSEvent.mouseLocation, frames: screens.map(\.frame)).map { screens[$0] }
            ?? screens[0]
        let visible = Self.usableArea(of: screen)
        let position = savedPosition(for: screen) ?? .bottomCenter
        // Orientation first: it decides the size the spot is laid out for.
        let spot = position.frame(size: CGSize(width: 68, height: 14), in: visible)
        model.vertical = PillPlacement.isVertical(spot, in: visible)
        hosting?.layoutSubtreeIfNeeded()
        let size = hosting == nil ? panel.frame.size : contentSize()
        let pill = position.frame(size: CGSize(width: size.width - 2 * Self.shadowPadding, height: size.height - 2 * Self.shadowPadding), in: visible)
        setBody(pill, of: panel, display: false)
    }

    private func savedPosition(for screen: NSScreen) -> PillPlacement.Position? {
        guard let all = defaults.dictionary(forKey: Self.positionsKey) as? [String: [Double]],
            let value = all[Self.key(for: screen)], value.count == 2
        else { return nil }
        return PillPlacement.Position(x: value[0], y: value[1])
    }

    private func save(_ pill: CGRect, on screen: NSScreen) {
        var all = defaults.dictionary(forKey: Self.positionsKey) as? [String: [Double]] ?? [:]
        let position = PillPlacement.Position(frame: pill, in: Self.usableArea(of: screen))
        all[Self.key(for: screen)] = [position.x, position.y]
        defaults.set(all, forKey: Self.positionsKey)
        defaults.set(Self.key(for: screen), forKey: Self.displayKey)
    }

    private func reassert(reposition: Bool) {
        guard isEnabled, let panel else { return }
        if reposition { place(panel) } else { reclamp() }
        if ordersFront { panel.orderFrontRegardless() }
    }

    // MARK: - Drag

    private func dragChanged() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        // Hover state is left alone mid-drag: swapping the view under the
        // gesture would end the drag.
        if dragStart == nil { dragStart = (mouse, panel.frame.origin) }
        // The pill is where the pointer puts it until the drop settles it.
        resting = nil
        guard let start = dragStart else { return }
        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
    }

    /// On release: onto the display the pill was dropped on, clamped inside
    /// it, snapped to a near edge (vertical on a side edge), and remembered.
    private func dragEnded() {
        guard let panel else { return }
        dragStart = nil
        guard let screen = Self.screen(for: body(of: panel)) else { return }
        let visible = Self.usableArea(of: screen)
        var pill = PillPlacement.settle(body(of: panel), in: visible)
        let vertical = PillPlacement.isVertical(pill, in: visible)
        if vertical != model.vertical {
            model.vertical = vertical
            hosting?.layoutSubtreeIfNeeded()
            let size = hosting == nil ? panel.frame.size : contentSize()
            let inner = CGSize(width: size.width - 2 * Self.shadowPadding, height: size.height - 2 * Self.shadowPadding)
            pill = PillPlacement.settle(
                CGRect(x: pill.midX - inner.width / 2, y: pill.midY - inner.height / 2, width: inner.width, height: inner.height), in: visible
            )
        }
        setBody(pill, of: panel)
        save(pill, on: screen)
        // The drop may leave the pointer outside the (settled) pill.
        let inside = panel.frame.contains(NSEvent.mouseLocation)
        if inside != hover.pointerInside { sendHover(inside ? .pointerEntered : .pointerExited) }
        pointerMoved()
    }
}
