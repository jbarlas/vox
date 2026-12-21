import Foundation

/// Turns raw hotkey press/release events into dictation commands for every
/// `HotkeyConfig.Activation` mode. Pure and clock-free (callers pass the time
/// of each event) so the timing rules can be unit-tested without Carbon.
///
/// `.holdOrDoubleTap` works like Wispr Flow:
/// - hold the chord and speak, release to transcribe (push-to-talk);
/// - tap it twice quickly to lock recording on, hands-free, until the next
///   press.
///
/// Recording starts on the first press in every mode, so holding never pays
/// a double-tap detection delay. A press released within `tapMaxDuration`
/// is a tap, not a hold: recording keeps going for up to `doubleTapWindow`
/// waiting for the second tap. If none comes the tap was an accident and the
/// recording is cancelled rather than transcribed.
public struct HotkeyActivationMachine: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// The chord is down and recording; release stops it (or, if the
        /// press was short, waits for a second tap).
        case holding(pressedAt: TimeInterval)
        /// A short tap was released; a second press before the deadline
        /// locks recording on.
        case awaitingSecondTap(deadline: TimeInterval)
        /// The second tap of a double-tap is still held. Its release changes
        /// nothing: the recording is already locked.
        case lockingKeyDown
        /// Hands-free: recording until the next press.
        case locked
        /// A press stopped the recording; swallow its release so a held key
        /// can't start or stop anything else.
        case stoppingKeyDown
    }

    public enum Action: Equatable, Sendable {
        case start
        /// Stop recording and transcribe what was captured.
        case stop
        /// Stop recording and throw it away (an accidental single tap).
        case cancel
        /// Recording is now hands-free; tell the HUD.
        case locked
        /// Call `tapWindowElapsed(at:)` after this many seconds.
        case scheduleTapTimeout(TimeInterval)
    }

    /// Longest press that still counts as a tap.
    public static let defaultTapMaxDuration: TimeInterval = 0.3
    /// Longest gap between a tap's release and the second press.
    public static let defaultDoubleTapWindow: TimeInterval = 0.3

    public var activation: HotkeyConfig.Activation
    public let tapMaxDuration: TimeInterval
    public let doubleTapWindow: TimeInterval
    public private(set) var phase: Phase = .idle

    public init(
        activation: HotkeyConfig.Activation,
        tapMaxDuration: TimeInterval = defaultTapMaxDuration,
        doubleTapWindow: TimeInterval = defaultDoubleTapWindow
    ) {
        self.activation = activation
        self.tapMaxDuration = tapMaxDuration
        self.doubleTapWindow = doubleTapWindow
    }

    /// True while recording is hands-free (shown in the HUD).
    public var isLocked: Bool {
        phase == .locked || phase == .lockingKeyDown
    }

    public mutating func press(at time: TimeInterval) -> [Action] {
        switch phase {
        case .idle:
            switch activation {
            case .toggle:
                phase = .locked
                return [.start]
            case .pressAndHold, .holdOrDoubleTap:
                phase = .holding(pressedAt: time)
                return [.start]
            }
        case .awaitingSecondTap(let deadline):
            guard time <= deadline else {
                // The timeout callback is late; the tap window really ended.
                // Treat this press as the next one after an accidental tap.
                phase = .stoppingKeyDown
                return [.cancel]
            }
            phase = .lockingKeyDown
            return [.locked]
        case .locked:
            phase = .stoppingKeyDown
            return [.stop]
        case .holding, .lockingKeyDown, .stoppingKeyDown:
            // Carbon can repeat a press without a release in between (e.g.
            // after a missed key-up); ignore it.
            return []
        }
    }

    public mutating func release(at time: TimeInterval) -> [Action] {
        switch phase {
        case .holding(let pressedAt):
            if activation == .holdOrDoubleTap, time - pressedAt <= tapMaxDuration {
                phase = .awaitingSecondTap(deadline: time + doubleTapWindow)
                return [.scheduleTapTimeout(doubleTapWindow)]
            }
            phase = .idle
            return [.stop]
        case .lockingKeyDown:
            phase = .locked
            return []
        case .stoppingKeyDown:
            phase = .idle
            return []
        case .idle, .awaitingSecondTap, .locked:
            return []
        }
    }

    /// The tap timeout scheduled by `.scheduleTapTimeout` fired.
    public mutating func tapWindowElapsed(at time: TimeInterval) -> [Action] {
        guard case .awaitingSecondTap(let deadline) = phase, time >= deadline else { return [] }
        phase = .idle
        return [.cancel]
    }

    /// A dictation was started from somewhere other than the hotkey (the menu
    /// bar). The next press should stop it, whatever the mode.
    public mutating func dictationStartedElsewhere() {
        if phase == .idle { phase = .locked }
    }

    /// The recording ended on its own (silence, the duration cap, a failure)
    /// or was stopped from the menu bar. A key still held keeps swallowing
    /// its release.
    public mutating func recordingEnded() {
        switch phase {
        case .holding, .lockingKeyDown, .stoppingKeyDown:
            phase = .stoppingKeyDown
        case .idle, .awaitingSecondTap, .locked:
            phase = .idle
        }
    }
}
