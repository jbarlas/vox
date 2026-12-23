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
    /// toolbar makes macOS lay the traffic lights out inset from the window
    /// corner, on the floating sidebar's glass, as in its own Liquid Glass
    /// apps; with no toolbar they sit in the window's corner, outside the
    /// inset panel. The offscreen renders use the same chrome.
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
    }

    // Full screen hides the traffic lights, so the toolbar band would only
    // push the panes down: hide it there and bring it back on exit.
    func windowWillEnterFullScreen(_ notification: Notification) {
        (notification.object as? NSWindow)?.toolbar?.isVisible = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        (notification.object as? NSWindow)?.toolbar?.isVisible = true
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
