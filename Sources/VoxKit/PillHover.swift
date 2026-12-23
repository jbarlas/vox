import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The idle pill's look, style A "Hairline" (glass-restore mockup §2):
/// a 36×5 pt glass hairline at 45% opacity, 80% while the pointer is within
/// 80 pt; hovered for 60 ms it grows to 64×22 pt with the logo's nine bars
/// breathing; on leaving it waits 400 ms before it shrinks back. A click
/// starts recording from either state. Platform-independent so the timing
/// rules are unit-tested; `PillController` runs the timers it asks for.
public enum PillHoverState: Equatable, Sendable {
    /// The hairline.
    case collapsed
    /// Pointer inside; growing after `PillHoverMachine.intentDelay`.
    case pending
    /// Grown: the 64×22 pt pill with the breathing wave.
    case expanded
    /// Pointer left the grown pill; shrinks after `PillHoverMachine.leaveGrace`.
    case leaving
    /// A dictation is on (any HUD phase but hidden): the pill is the HUD.
    case busy

    /// Whether the pill is drawn grown (with the wave).
    public var isExpanded: Bool { self == .expanded || self == .leaving }
}

public enum PillHoverEvent: Equatable, Sendable {
    case pointerEntered
    case pointerExited
    case intentElapsed(generation: Int)
    case graceElapsed(generation: Int)
    /// The pill's HUD phase changed; `idle` is true when it went back to hidden.
    case phaseChanged(idle: Bool)
}

public struct PillHoverMachine: Equatable, Sendable {
    /// Hover this long before the hairline grows (ignores a pointer passing by).
    public static let intentDelay: TimeInterval = 0.060
    /// After the pointer leaves, the grown pill waits this long before shrinking.
    public static let leaveGrace: TimeInterval = 0.400
    /// Grow and shrink: a 220 ms spring with a slight overshoot.
    public static let resizeDuration: TimeInterval = 0.220
    /// Opacity change when the pointer comes near or goes: 180 ms ease.
    public static let fadeDuration: TimeInterval = 0.180

    public enum Effect: Equatable, Sendable {
        case none
        case schedule(after: TimeInterval, Timer, generation: Int)
    }

    public enum Timer: Equatable, Sendable { case intent, grace }

    public private(set) var state: PillHoverState = .collapsed
    public private(set) var pointerInside = false
    /// Bumped on every transition, so a timer from an older one is ignored.
    public private(set) var generation = 0

    public init() {}

    @discardableResult
    public mutating func send(_ event: PillHoverEvent) -> Effect {
        switch event {
        case .pointerEntered:
            pointerInside = true
            switch state {
            case .collapsed: return move(to: .pending, timer: .intent, after: Self.intentDelay)
            case .leaving: return move(to: .expanded)
            case .pending, .expanded, .busy: return .none
            }
        case .pointerExited:
            pointerInside = false
            switch state {
            case .pending: return move(to: .collapsed)
            case .expanded: return move(to: .leaving, timer: .grace, after: Self.leaveGrace)
            case .collapsed, .leaving, .busy: return .none
            }
        case .intentElapsed(let g):
            guard g == generation, state == .pending else { return .none }
            return move(to: .expanded)
        case .graceElapsed(let g):
            guard g == generation, state == .leaving else { return .none }
            return move(to: .collapsed)
        case .phaseChanged(let idle):
            if !idle { return state == .busy ? .none : move(to: .busy) }
            guard state == .busy else { return .none }
            // Back to idle under the pointer: grown straight away (it was
            // just the HUD), else the hairline.
            return move(to: pointerInside ? .expanded : .collapsed)
        }
    }

    private mutating func move(to next: PillHoverState, timer: Timer? = nil, after delay: TimeInterval = 0) -> Effect {
        state = next
        generation += 1
        guard let timer else { return .none }
        return .schedule(after: delay, timer, generation: generation)
    }
}

/// The collapsed hairline's opacity and the "pointer is near" rule.
public enum PillProximity {
    /// Within this distance of the pill's centre, the hairline brightens.
    public static let nearDistance: CGFloat = 80
    public static let restingOpacity: Double = 0.45
    public static let nearOpacity: Double = 0.80

    public static func isNear(_ pointer: CGPoint, to pill: CGRect) -> Bool {
        hypot(pointer.x - pill.midX, pointer.y - pill.midY) < nearDistance
    }

    /// Whether the pointer's position is needed: only while the hairline
    /// is collapsed (or about to grow). Grown or busy, the pill is opaque.
    public static func watchesPointer(_ state: PillHoverState) -> Bool {
        state == .collapsed || state == .pending
    }

    /// The pill's opacity: dimmed only as the collapsed hairline.
    public static func opacity(for state: PillHoverState, near: Bool) -> Double {
        state.isExpanded || state == .busy ? 1 : (near ? nearOpacity : restingOpacity)
    }
}

/// Sizes for style A, horizontal (swap width and height for a side edge).
public enum PillHairline {
    public static let collapsed = CGSize(width: 36, height: 5)
    public static let expanded = CGSize(width: 64, height: 22)

    public static func size(expanded: Bool, vertical: Bool) -> CGSize {
        let size = expanded ? Self.expanded : collapsed
        return vertical ? CGSize(width: size.height, height: size.width) : size
    }
}

/// The logo's waveform: nine bars in a diamond envelope, coloured
/// green-teal at the top through cyan to deep blue at the bottom.
public enum LogoWave {
    public static let envelope: [Double] = [0.15, 0.29, 0.46, 0.72, 1, 0.72, 0.46, 0.29, 0.15]
    /// The breathing wave's period.
    public static let period: TimeInterval = 1.2
    /// Gradient stops, top to bottom (location, colour).
    public static let gradient: [(location: Double, color: VoxColorSpec.RGB)] = [
        (0.00, VoxColorSpec.RGB(0x9A / 255.0, 0xF8 / 255.0, 0xC0 / 255.0)),
        (0.16, VoxColorSpec.RGB(0x2A / 255.0, 0xD6 / 255.0, 0xA6 / 255.0)),
        (0.38, VoxColorSpec.RGB(0x1E / 255.0, 0xC8 / 255.0, 0xEE / 255.0)),
        (0.60, VoxColorSpec.RGB(0x1C / 255.0, 0x93 / 255.0, 0xF3 / 255.0)),
        (0.80, VoxColorSpec.RGB(0x15 / 255.0, 0x57 / 255.0, 0xE8 / 255.0)),
        (1.00, VoxColorSpec.RGB(0x0C / 255.0, 0x2F / 255.0, 0x9F / 255.0)),
    ]

    /// Each bar's height as a fraction (0...1) of the wave's height at
    /// `time` seconds: the envelope times a travelling breath between 44%
    /// and 100% (`0.72 ± 0.28`), so the diamond keeps its shape. Still
    /// (the plain envelope) when `animated` is false (Reduce Motion).
    public static func scales(at time: TimeInterval, animated: Bool = true) -> [Double] {
        envelope.enumerated().map { index, level in
            guard animated else { return level }
            let k = 0.72 + 0.28 * sin(time / period * 2 * .pi - Double(index) * 0.7)
            return level * k
        }
    }

    /// Bar heights in points for a wave `height` tall with bars `barWidth`
    /// wide: the shortest stays about 1.6× as tall as wide, like the logo's.
    public static func heights(at time: TimeInterval, height: CGFloat, barWidth: CGFloat, animated: Bool = true) -> [CGFloat] {
        let floor = barWidth * 1.6
        return scales(at: time, animated: animated).map { floor + (height - floor) * CGFloat($0) }
    }
}
