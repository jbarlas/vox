/// Whether Vox is a regular app (Dock icon, app switcher entry, menu bar) or
/// menu-bar-only, from which of its windows are open — and what to do on
/// each change. Pure state, so the app's AppKit glue only applies `Action`s
/// and the rules can be unit-tested without a Mac.
///
/// Vox starts as an `LSUIElement` (accessory) app. Known AppKit quirks this
/// encodes:
/// - Switching to `.regular` doesn't show the menu bar until Vox is
///   activated *after* the switch, so every show ends in `.activateSelf`.
/// - Switching back to `.accessory` can leave Vox active with no window and
///   no menu bar, where the next hotkey paste would land nowhere. So Vox
///   gives activation up (`.yieldActivation`) and lets the window server pick
///   the next app, as it would after closing any app's last window. It never
///   names an app to activate: one remembered from when the window opened
///   can have been switched away from (Cmd-Tab) or quit since.
/// - A panel opened from the window (About) would outlive the Dock icon, so
///   closing the last window closes it too.
public struct WindowPresence: Equatable, Sendable {
    public enum Policy: Equatable, Sendable {
        case accessory
        case regular
    }

    public enum Action: Equatable, Sendable {
        case setPolicy(Policy)
        /// Bring Vox (and its menu bar) to the front.
        case activateSelf
        /// Stop being the active app and let macOS activate the next one.
        case yieldActivation
        /// Close auxiliary panels (About) that belong to the open window.
        case closeAuxiliaryWindows
    }

    public private(set) var policy: Policy = .accessory
    /// Identifiers of the windows that keep Vox regular.
    public private(set) var openWindows: Set<String> = []

    public init() {}

    /// A window is about to be shown.
    public mutating func show(_ window: String) -> [Action] {
        openWindows.insert(window)
        var actions: [Action] = []
        if policy != .regular {
            policy = .regular
            actions.append(.setPolicy(.regular))
        }
        actions.append(.activateSelf)
        return actions
    }

    /// A window closed (not minimised: a minimised window keeps the Dock
    /// icon so it can be restored from there). `isActive`: whether Vox is
    /// the active app at that moment.
    public mutating func closed(_ window: String, isActive: Bool) -> [Action] {
        guard openWindows.remove(window) != nil, openWindows.isEmpty else { return [] }
        var actions: [Action] = [.closeAuxiliaryWindows]
        if policy != .accessory {
            policy = .accessory
            actions.append(.setPolicy(.accessory))
        }
        if isActive { actions.append(.yieldActivation) }
        return actions
    }
}
