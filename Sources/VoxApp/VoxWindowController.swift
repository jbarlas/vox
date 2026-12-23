import AppKit
import SwiftUI
import VoxKit

/// What `WindowPresence`'s actions do to the running app. The real one
/// drives NSApp; the offscreen check (`--check-window-presence`) records.
@MainActor
protocol ActivationHost: AnyObject {
    var isActive: Bool { get }
    func setActivationPolicy(_ policy: WindowPresence.Policy)
    func activateSelf()
    func yieldActivation()
    func closeAuxiliaryWindows()
}

@MainActor
final class AppActivationHost: ActivationHost {
    /// The standard About panel, once shown (AppDelegate.showAbout).
    weak var aboutPanel: NSWindow?

    var isActive: Bool { NSApp.isActive }

    func setActivationPolicy(_ policy: WindowPresence.Policy) {
        NSApp.setActivationPolicy(policy == .regular ? .regular : .accessory)
    }

    func activateSelf() {
        NSApp.activate(ignoringOtherApps: true)
        // Right after `.accessory` → `.regular`, the menu bar only appears
        // once Vox is activated again on a later turn of the run loop.
        DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Hiding makes the window server activate the next app in its order
    /// (what closing any app's last window does). Unhidden again a turn later
    /// without activating, so the menu bar popover keeps working normally.
    func yieldActivation() {
        NSApp.hide(nil)
        DispatchQueue.main.async { NSApp.unhideWithoutActivation() }
    }

    func closeAuxiliaryWindows() {
        aboutPanel?.close()
        aboutPanel = nil
    }
}

/// Owns the Vox window: creates it on first open, reopens it on a section,
/// and keeps the activation policy in step with it (`WindowPresence`).
@MainActor
final class VoxWindowController: NSObject, NSWindowDelegate {
    static let windowID = "main"
    static let autosaveName = "VoxWindow"

    private let host: ActivationHost
    private let makeContent: () -> NSViewController
    /// False only for the offscreen check: the window is never ordered in.
    private let ordersFront: Bool
    private(set) var window: NSWindow?
    private(set) var presence = WindowPresence()

    init(host: ActivationHost, ordersFront: Bool = true, makeContent: @escaping () -> NSViewController) {
        self.host = host
        self.ordersFront = ordersFront
        self.makeContent = makeContent
    }

    func open(section: VoxSection? = nil) {
        if let section {
            UserDefaults.standard.set(section.rawValue, forKey: VoxWindowView.sectionKey)
        }
        let window = self.window ?? makeWindow()
        // Regular before the window comes up, so it opens as a normal app
        // window (in the app switcher, with the menu bar).
        apply(presence.show(Self.windowID))
        if ordersFront { window.makeKeyAndOrderFront(nil) }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: VoxWindow.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Vox"
        Self.applyChrome(to: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Content first: a hosting controller resizes the window to its own
        // ideal size when set, which would undo a restored frame.
        window.contentViewController = makeContent()
        window.contentMinSize = VoxWindow.minimumSize
        window.setContentSize(VoxWindow.defaultSize)
        window.setFrameAutosaveName(Self.autosaveName)
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        self.window = window
        return window
    }

    /// Hidden title bar: the content runs to the top edge. An empty unified
    /// toolbar gives the title bar the height for the traffic lights to sit
    /// inset on the floating sidebar's glass, and `TrafficLightPlacer` puts
    /// them there (`SidebarChrome.lightOrigins`): left to AppKit they can
    /// stay in the window's corner, outside the inset panel (seen on macOS
    /// 27). The offscreen renders use the same chrome.
    static func applyChrome(to window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let toolbar = NSToolbar(identifier: "VoxWindow")
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        // No line or band under the (empty) toolbar on macOS 13–15, where
        // a unified toolbar can draw one over content scrolled beneath it.
        window.titlebarSeparatorStyle = .none
        TrafficLightPlacer.install(in: window)
    }

    // Full screen hides the traffic lights, so the toolbar band would only
    // push the panes down: hide it there and bring it back on exit.
    func windowWillEnterFullScreen(_ notification: Notification) {
        (notification.object as? NSWindow)?.toolbar?.isVisible = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        window.toolbar?.isVisible = true
        TrafficLightPlacer.place(in: window)
    }

    func windowDidResize(_ notification: Notification) {
        (notification.object as? NSWindow).map(TrafficLightPlacer.place(in:))
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        // Deferred a turn so AppKit finishes closing before the Dock icon and
        // menu bar go; skipped if the window was reopened meanwhile.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window?.isVisible != true else { return }
            self.apply(self.presence.closed(Self.windowID, isActive: self.host.isActive))
        }
    }

    private func apply(_ actions: [WindowPresence.Action]) {
        for action in actions {
            switch action {
            case .setPolicy(let policy): host.setActivationPolicy(policy)
            case .activateSelf: host.activateSelf()
            case .yieldActivation: host.yieldActivation()
            case .closeAuxiliaryWindows: host.closeAuxiliaryWindows()
            }
        }
    }
}

/// Moves the window's traffic lights onto the floating sidebar panel, at
/// `SidebarChrome.lightOrigins`. AppKit lays the title bar out again (on a
/// resize, a key change, a full-screen exit) and puts them back in its own
/// spot, so each button's frame changes are watched and the lights are
/// re-placed after every move AppKit makes.
@MainActor
enum TrafficLightPlacer {
    static let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    private static var observerKey: UInt8 = 0
    /// Set while the lights move: each move posts a frame change, which must
    /// not start another placement part-way through this one.
    private static var placing = false

    static func install(in window: NSWindow) {
        defer { place(in: window) }
        guard objc_getAssociatedObject(window, &observerKey) == nil else { return }
        let observers = Observers()
        // AppKit's own spacing between the buttons, read before any move.
        let initial = buttonTypes.compactMap { window.standardWindowButton($0) }
        if initial.count == buttonTypes.count {
            observers.spacing = SidebarChrome.spacing(between: initial[0].frame, and: initial[1].frame)
        }
        for button in buttonTypes.compactMap({ window.standardWindowButton($0) }) {
            button.postsFrameChangedNotifications = true
            observers.tokens.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: button, queue: .main
            ) { [weak window] _ in
                MainActor.assumeIsolated { window.map(place(in:)) }
            })
        }
        observers.tokens.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated { window.map(place(in:)) }
        })
        objc_setAssociatedObject(window, &observerKey, observers, .OBJC_ASSOCIATION_RETAIN)
    }

    static func place(in window: NSWindow) {
        guard !placing, !window.styleMask.contains(.fullScreen), let content = window.contentView else { return }
        let buttons = buttonTypes.compactMap { window.standardWindowButton($0) }
        guard buttons.count == buttonTypes.count, let titlebar = buttons[0].superview else { return }
        let height = content.bounds.height
        let rightToLeft = window.windowTitlebarLayoutDirection == .rightToLeft
        // The laid-out panel when there is one; right to left, its fixed
        // geometry (8 pt in from the window's right edge, the sidebar's
        // width), which doesn't depend on how SwiftUI reports a mirrored frame.
        let measured = VoxSidebar.measuredFrame
        let panel = rightToLeft || measured.isNull || measured.isEmpty
            ? SidebarChrome.defaultPanel(
                width: VoxWindowView.sidebarWidth, height: height, windowWidth: content.bounds.width, rightToLeft: rightToLeft
            )
            : measured
        let spacing = (objc_getAssociatedObject(window, &observerKey) as? Observers)?.spacing ?? 6
        placing = true
        defer { placing = false }
        let origins = SidebarChrome.lightOrigins(
            panel: panel, sizes: buttons.map(\.frame.size), spacing: spacing, rightToLeft: rightToLeft
        )
        for (button, origin) in zip(buttons, origins) {
            // Top-left window coordinates to the title bar's own.
            let inWindow = NSRect(x: origin.x, y: height - origin.y - button.frame.height, width: button.frame.width, height: button.frame.height)
            var target = titlebar.convert(inWindow, from: nil).origin
            // Never outside the title bar: a button there draws clipped and
            // takes no clicks. A short title bar gets them as low as it allows.
            target.y = min(max(target.y, titlebar.bounds.minY), titlebar.bounds.maxY - button.frame.height)
            if abs(button.frame.minX - target.x) > 0.25 || abs(button.frame.minY - target.y) > 0.25 {
                button.setFrameOrigin(target)
            }
        }
    }

    private final class Observers {
        var tokens: [NSObjectProtocol] = []
        var spacing: CGFloat = 6
        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
}
