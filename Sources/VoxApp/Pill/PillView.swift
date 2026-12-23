import SwiftUI
import VoxKit

/// The pill and its shadow room. Sized by its content (`fixedSize`): the
/// panel follows it (`PillController.fitToContent`).
struct PillRootView: View {
    @ObservedObject var model: PillModel

    var body: some View {
        PillBody(model: model)
            .padding(PillController.shadowPadding)
            .fixedSize()
    }
}

struct PillBody: View {
    @ObservedObject var model: PillModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .onChanged { _ in model.actions.dragChanged() }
                    .onEnded { _ in model.actions.dragEnded() }
            )
            // The pill is on glass with the logo's waveform, the capsule HUD
            // isn't (`HUDCapsule` reads this).
            .environment(\.voxPillStyle, true)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.85), value: phaseKey)
            // Hover: 220 ms with a slight overshoot.
            .animation(
                reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: PillHoverMachine.resizeDuration, dampingFraction: 0.72),
                value: model.hovered
            )
            .animation(.easeInOut(duration: PillHoverMachine.fadeDuration), value: model.near)
    }

    private var phaseKey: String {
        "\(PhaseKey(model.phase, locked: model.locked))-\(model.vertical)"
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .hidden:
            PillHairlineView(
                vertical: model.vertical, expanded: model.hovered,
                opacity: model.hovered ? 1 : (model.near ? PillProximity.nearOpacity : PillProximity.restingOpacity),
                start: model.actions.startOrStop
            )
        default:
            if model.vertical {
                VerticalCapsule(phase: model.phase, meter: model.meter, locked: model.locked)
                    .onTapGesture { if case .recording = model.phase { model.actions.startOrStop() } }
            } else {
                // The HUD capsule, on glass with the logo wave. A click while recording stops.
                HUDCapsule(phase: model.phase, meter: model.meter, locked: model.locked)
                    .onTapGesture { if case .recording = model.phase { model.actions.startOrStop() } }
            }
        }
    }
}

private struct VoxPillStyleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Inside the Vox pill: glass chrome and the logo-style waveform.
    var voxPillStyle: Bool {
        get { self[VoxPillStyleKey.self] }
        set { self[VoxPillStyleKey.self] = newValue }
    }
}

/// The pill's background: real Liquid Glass on macOS 26+ (with the same
/// faint lift as the window's cards), else the HUD's material with its
/// border and shadow.
struct PillChrome<S: Shape>: ViewModifier {
    let shape: S
    var shadowRadius: CGFloat = 10
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26, *), VoxTheme.usesGlass {
            content
                .glassEffect(.regular.tint(VoxTheme.glassLift(colorScheme)), in: shape) // contrast-ok: glass tint, not text
        } else {
            content
                .background(
                    shape.fill(.regularMaterial)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: shadowRadius, y: shadowRadius * 0.3)
                )
                .overlay(shape.stroke(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08), lineWidth: 0.5))
                .clipShape(shape)
        }
    }
}

extension View {
    func pillChrome(shadowRadius: CGFloat = 10) -> some View {
        modifier(PillChrome(shape: Capsule(style: .circular), shadowRadius: shadowRadius))
    }
}

/// Idle, style A "Hairline" (glass-restore mockup §2): a 36×5 pt glass
/// hairline at 45% (80% with the pointer near). Hovered, it grows to
/// 64×22 pt with the logo's nine bars breathing. A click starts dictation;
/// Hide is in the right-click menu.
struct PillHairlineView: View {
    let vertical: Bool
    let expanded: Bool
    let opacity: Double
    let start: () -> Void

    var body: some View {
        let size = PillHairline.size(expanded: expanded, vertical: vertical)
        ZStack {
            Color.clear
            if expanded {
                LogoWaveView(vertical: vertical)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .pillChrome(shadowRadius: expanded ? 10 : 4)
        .opacity(opacity) // contrast-ok: the idle hairline's resting opacity, no text
        .contentShape(Rectangle())
        .onTapGesture(perform: start)
        .accessibilityElement()
        .accessibilityLabel("Vox")
        .accessibilityHint("Click to start dictation; drag to move; right-click to hide")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Start dictation", start)
    }
}

/// The logo's nine bars in their diamond, breathing on a 1.2 s period
/// (`LogoWave`); still under Reduce Motion. Ticks only while shown.
struct LogoWaveView: View {
    let vertical: Bool
    var barWidth: CGFloat = 3
    var gap: CGFloat = 1.6
    var length: CGFloat = 16
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let span = CGFloat(LogoWave.envelope.count) * barWidth + CGFloat(LogoWave.envelope.count - 1) * gap
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            Canvas { context, size in
                let heights = LogoWave.heights(
                    at: timeline.date.timeIntervalSinceReferenceDate, height: length, barWidth: barWidth, animated: !reduceMotion
                )
                // One gradient across the whole wave, top to bottom (left to
                // right when vertical), as in the logo.
                let shading = GraphicsContext.Shading.linearGradient(
                    VoxTheme.logoWaveGradient, startPoint: .zero,
                    endPoint: vertical ? CGPoint(x: size.width, y: 0) : CGPoint(x: 0, y: size.height)
                )
                for (index, height) in heights.enumerated() {
                    let along = CGFloat(index) * (barWidth + gap)
                    let rect = vertical
                        ? CGRect(x: (size.width - height) / 2, y: along, width: height, height: barWidth)
                        : CGRect(x: along, y: (size.height - height) / 2, width: barWidth, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: shading)
                }
            }
        }
        .frame(width: vertical ? length : span, height: vertical ? span : length)
        .accessibilityHidden(true)
    }
}

/// The HUD's states turned vertical for a side edge: while recording a 44 pt
/// column (dot, waveform top-oldest to bottom-newest, clock); otherwise a
/// 44 pt disc with the phase's icon.
struct VerticalCapsule: View {
    let phase: HUDPhase
    let meter: MeterBox
    var locked = false

    var body: some View {
        content
            .frame(width: 44)
            .pillChrome()
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .recording(let since):
            VStack(spacing: 6) {
                RecordingDot()
                // Rotated clockwise: the oldest bars (the left end) on top.
                Waveform(meter: meter)
                    .frame(width: 150, height: 24)
                    .rotationEffect(.degrees(90))
                    .frame(width: 24, height: 150)
                ElapsedText(since: since, style: .clock)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(VoxTheme.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white) // contrast-ok: glyph on the indigo fill
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(VoxTheme.accent))
                }
            }
            .padding(.vertical, 10)
            .accessibilityLabel(locked ? "Recording hands-free" : "Recording")
        case .hidden, .starting:
            PhaseIcon(symbol: "mic.fill", tint: .secondary, palette: false)
                .frame(height: 44)
                .accessibilityLabel("Starting")
        case .transcribing, .refining:
            Spinner()
                .frame(height: 44)
                .accessibilityLabel(phase == .transcribing ? "Transcribing" : "Waiting for LLM")
        case .succeeded(let outcome):
            Group {
                if outcome.style == .success {
                    PhaseIcon(symbol: "checkmark.circle.fill", tint: VoxTheme.successTint)
                } else {
                    PhaseIcon(symbol: "waveform", tint: .secondary, palette: false)
                }
            }
            .frame(height: 44)
            .help(outcome.title)
            .accessibilityLabel(outcome.title)
        case .failed(let failure):
            PhaseIcon(
                symbol: failure.fallbackNote == nil ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
                tint: failure.fallbackNote == nil ? VoxTheme.errorTint : VoxTheme.warningTint
            )
            .frame(height: 44)
            .help([failure.title, failure.fallbackNote ?? failure.detail].compactMap { $0 }.joined(separator: " — "))
            .accessibilityLabel(failure.title)
        }
    }
}
