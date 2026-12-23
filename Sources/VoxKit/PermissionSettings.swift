import Foundation

/// A Privacy & Security pane Vox sends the user to when a grant is missing.
///
/// The system prompts (`AXIsProcessTrustedWithOptions`, `requestAccess`)
/// appear only when the app has no entry in the list yet. Once an entry
/// exists — switched off, or stale because the app's signature no longer
/// matches the requirement macOS stored — they return silently, so every
/// Grant button also opens the pane itself.
public enum PermissionSettingsPane: String, CaseIterable, Sendable {
    case accessibility = "Privacy_Accessibility"
    case microphone = "Privacy_Microphone"

    /// Opens System Settings at this pane.
    public var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")!
    }

    /// Shown under the warning after Grant, for an entry that is already
    /// listed but doesn't take.
    public var alreadyListedHint: String {
        switch self {
        case .accessibility:
            return "If Vox is already listed, switch it off and on, or remove it with − and add it again."
        case .microphone:
            return "If Vox is already listed, switch it off and on."
        }
    }
}

/// How long to keep re-checking a grant after the user is sent to System
/// Settings, so the warning clears by itself once they switch Vox on.
/// Neither grant has a change notification, so this polls.
public struct PermissionPollPolicy: Equatable, Sendable {
    public var interval: TimeInterval
    public var timeout: TimeInterval

    public init(interval: TimeInterval = 1, timeout: TimeInterval = 120) {
        self.interval = interval
        self.timeout = timeout
    }

    /// Whether to check again, `elapsed` seconds after polling started.
    /// Stops for good once the grant is seen.
    public func shouldPollAgain(elapsed: TimeInterval, granted: Bool) -> Bool {
        interval > 0 && !granted && elapsed + interval <= timeout
    }

    /// At most this many checks follow the first one.
    public var maxPolls: Int {
        interval > 0 ? Int((timeout / interval).rounded(.down)) : 0
    }
}
