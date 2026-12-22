import AppKit
import SwiftUI
import VoxKit

/// What `WindowPresence`'s actions do to the running app. The real one
/// drives NSApp; the offscreen check (`--check-window-presence`) records.
@MainActor
protocol ActivationHost: AnyObject {
    var ownPID: Int32 { get }
    var frontmostPID: Int32? { get }
    var isActive: Bool { get }
    func setActivationPolicy(_ policy: WindowPresence.Policy)
    func activateSelf()
    func activate(pid: Int32)
    func closeAuxiliaryWindows()
}

@MainActor
final class AppActivationHost: ActivationHost {
    /// The standard About panel, once shown (AppDelegate.showAbout).
    weak var aboutPanel: NSWindow?

    var ownPID: Int32 { ProcessInfo.processInfo.processIdentifier }
    var frontmostPID: Int32? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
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

    func activate(pid: Int32) {
        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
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
        apply(presence.show(Self.windowID, frontmost: host.frontmostPID, ownPID: host.ownPID))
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
        // Hidden title bar: the traffic lights sit over the sidebar and the
        // content runs to the top edge.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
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
            case .activate(let pid): host.activate(pid: pid)
            case .closeAuxiliaryWindows: host.closeAuxiliaryWindows()
            }
        }
    }
}
