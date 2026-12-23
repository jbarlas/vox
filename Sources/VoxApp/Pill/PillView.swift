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
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.85), value: animationKey)
    }

    private var animationKey: String {
        "\(PhaseKey(model.phase, locked: model.locked))-\(model.vertical)-\(model.hovered)"
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .hidden:
            if model.hovered {
                PillHover(vertical: model.vertical, start: model.actions.startOrStop, hide: model.actions.hide)
            } else {
                PillIdle(vertical: model.vertical)
            }
        default:
            if model.vertical {
                VerticalCapsule(phase: model.phase, meter: model.meter, locked: model.locked)
                    .onTapGesture { if case .recording = model.phase { model.actions.startOrStop() } }
            } else {
                // Today's HUD capsule, unchanged. A click while recording stops.
                HUDCapsule(phase: model.phase, meter: model.meter, locked: model.locked)
                    .onTapGesture { if case .recording = model.phase { model.actions.startOrStop() } }
            }
        }
    }
}

/// The capsule HUD's background, border and shadow, for the pill's own shapes.
private struct PillChrome<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(
                shape.fill(.regularMaterial)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 10, y: 3)
            )
            .overlay(shape.stroke(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08), lineWidth: 0.5))
            .clipShape(shape)
    }
}

private extension View {
    func pillChrome() -> some View { modifier(PillChrome(shape: Capsule(style: .circular))) }
}

/// Idle: today's waveform with no level — every bar at its 2.5 pt minimum —
/// so it reads as a flat line. Static: no timeline ticks while idle.
struct PillIdle: View {
    let vertical: Bool

    var body: some View {
        FlatWaveform(vertical: vertical, length: 48)
            .frame(width: vertical ? 14 : 68, height: vertical ? 68 : 14)
            .pillChrome()
            .accessibilityElement()
            .accessibilityLabel("Vox")
            .accessibilityHint("Hover for Start and Hide; drag to move")
    }
}

/// Hover: Start, the flat line, Hide ×. No mode, no grip: the whole pill drags.
struct PillHover: View {
    let vertical: Bool
    let start: () -> Void
    let hide: () -> Void

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        layout {
            Button(action: start) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white) // contrast-ok: glyph on the indigo fill
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(VoxTheme.accent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start dictation")
            FlatWaveform(vertical: vertical, length: 40)
                .frame(width: vertical ? 4 : 52, height: vertical ? 52 : 4)
            Button(action: hide) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(VoxTheme.secondaryText)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hide Vox pill")
        }
        .padding(5)
        .frame(width: vertical ? 32 : 120, height: vertical ? 120 : 32)
        .pillChrome()
    }
}

/// The HUD's 44 bars, drawn flat (no level), with the same old-to-new fade.
struct FlatWaveform: View {
    let vertical: Bool
    var length: CGFloat
    var bars = 44

    var body: some View {
        Canvas { context, size in
            let along = vertical ? size.height : size.width
            let across = vertical ? size.width : size.height
            let pitch = along / CGFloat(bars - 1)
            let barWidth = max(1, pitch * 0.55)
            let height: CGFloat = min(2.5, across)
            for index in 0..<bars {
                let age = CGFloat(index) / CGFloat(bars - 1)
                let position = CGFloat(index) * pitch
                let rect = vertical
                    ? CGRect(x: (across - height) / 2, y: position - barWidth / 2, width: height, height: barWidth)
                    : CGRect(x: position - barWidth / 2, y: (across - height) / 2, width: barWidth, height: height)
                context.fill(
                    Path(roundedRect: rect, cornerRadius: min(barWidth, height) / 2),
                    with: .color(VoxTheme.accent.opacity(0.25 + 0.75 * Double(min(1, age * 1.6))))
                )
            }
        }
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
