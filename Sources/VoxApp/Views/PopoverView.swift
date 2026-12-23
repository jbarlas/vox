import AppKit
import SwiftUI
import VoxCore
import VoxKit

/// The menu bar popover. On macOS 26+ NSPopover is itself Liquid Glass, so
/// the content inside uses quiet insets rather than a second layer of glass;
/// the one prominent button is glass too.
struct PopoverView: View {
    @ObservedObject var state: AppState
    var openWindow: (VoxSection?) -> Void = { _ in }
    /// One-time hint for configs from before hold-or-double-tap existed,
    /// which keep press-and-hold rather than switching silently.
    @AppStorage("doubleTapHintDismissed") private var doubleTapHintDismissed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Button(action: { state.toggleDictation() }) {
                Label(
                    state.status == .recording ? "Stop" : "Start dictation",
                    systemImage: state.status == .recording ? "stop.fill" : "mic.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .voxButton(.primary, size: .large)
            .keyboardShortcut(.defaultAction)
            .disabled(state.status == .processing)

            if state.status == .recording {
                LevelMeter(levelDB: state.inputLevelDB)
            }

            HStack(spacing: 6) {
                ModeMenuSection(
                    config: state.config,
                    app: state.lastExternalApp,
                    pickedMode: pickBinding,
                    setAppMode: { mode, app in state.setAppMode(mode, for: app) },
                    removeAppMode: { state.removeAppMode(bundleId: $0) },
                    openAppModes: { openWindow(.appModes) }
                )
                Spacer(minLength: 0)
                PillPicker(
                    label: "Output",
                    items: [(.autoPaste, "Paste"), (OutputConfig.Destination.clipboard, "Copy")],
                    selection: outputBinding,
                    compact: true
                )
                .fixedSize()
                .layoutPriority(1)
                .help("Paste into the frontmost app, or only copy to the clipboard")
            }
            if state.config.output.destination == .autoPaste, !state.accessibilityGranted {
                accessibilityWarning
            }

            SendToSection(state: state)

            if state.config.insightsSettings.isEnabled {
                TodayLine(model: state.insights) { openWindow(.insights) }
            }

            if state.config.hotkey.activation == .pressAndHold, !doubleTapHintDismissed {
                doubleTapHint
            }

            Divider()
            if let transcript = state.lastTranscript, !transcript.isEmpty {
                lastDictation(transcript)
                Divider()
            }

            // No Clear history here: one click in a menu bar popover is too
            // easy to hit. It lives in Privacy & data, behind a confirmation.
            HStack(spacing: 6) {
                Button { openWindow(nil) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "macwindow").foregroundStyle(VoxTheme.secondaryText)
                        Text("Open Vox").foregroundStyle(Color.primary)
                        Text("⌘O").foregroundStyle(VoxTheme.secondaryText)
                    }
                    .lineLimit(1)
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .keyboardShortcut("o")
                .accessibilityLabel("Open Vox")
                Spacer(minLength: 4)
                // Where a hidden pill comes back from.
                Button { state.setPillShown(!state.config.feedback.showsPill) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "capsule").foregroundStyle(VoxTheme.secondaryText)
                        Text(state.config.feedback.showsPill ? "Hide pill" : "Show pill")
                            .foregroundStyle(Color.primary)
                    }
                    .lineLimit(1)
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .help(state.config.feedback.showsPill ? "Hide the Vox pill" : "Show the Vox pill")
                .accessibilityLabel(state.config.feedback.showsPill ? "Hide Vox pill" : "Show Vox pill")
                Spacer(minLength: 4)
                Button { NSApp.terminate(nil) } label: {
                    HStack(spacing: 6) {
                        Text("Quit")
                        Text("⌘Q")
                    }
                    .foregroundStyle(VoxTheme.secondaryText)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q")
                .accessibilityLabel("Quit Vox")
            }
            .font(.system(size: 12.5))
        }
        .buttonStyle(VoxCapsuleButtonStyle(kind: .secondary, size: .small))
        .padding(16)
        .frame(width: 320)
        .tint(VoxTheme.accent)
        .onAppear { state.refreshPermissions() }
    }

    /// The Mode menu's pick, for the app it shows; an expired pick or one
    /// for another app reads as none.
    private var pickBinding: Binding<String?> {
        Binding(
            get: { state.modePick?.mode(forApp: state.lastExternalApp?.bundleID) },
            set: { mode in
                state.modePick = mode.map { ModePick(mode: $0, appBundleId: state.lastExternalApp?.bundleID) }
            }
        )
    }

    private var doubleTapHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("New: double-tap the shortcut to record hands-free")
                .font(.callout.weight(.semibold))
            Text("Keep holding it for push-to-talk as now; tap it twice to lock recording on until the next press.")
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Turn it on") {
                    state.save { $0.hotkey.activation = .holdOrDoubleTap }
                    doubleTapHintDismissed = true
                }
                .voxButton(.primary, size: .small)
                Button("Not now") { doubleTapHintDismissed = true }
                    .voxLink()
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VoxTheme.accent.opacity(0.10)))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white) // contrast-ok: glyph on the indigo fill
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VoxTheme.accent))
            VStack(alignment: .leading, spacing: 1) {
                Text(statusText).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    .layoutPriority(1)
                Text("\(state.config.model) · \(HotkeyManager.displayString(state.config.hotkey))")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            }
            Spacer(minLength: 0)
            Button { openWindow(.general) } label: { Image(systemName: "gearshape") }
                .buttonStyle(VoxIconButtonStyle())
                .help("Settings")
                .accessibilityLabel("Settings")
        }
    }

    private var accessibilityWarning: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VoxTheme.warningText)
                Text("Pasting needs Accessibility access.").foregroundStyle(Color.primary)
                Spacer(minLength: 0)
                Button("Grant…") { state.requestAccessibility() }
                    .voxLink()
            }
            .font(.caption)
            if state.grantRequested.contains(.accessibility) {
                Text(PermissionSettingsPane.accessibility.alreadyListedHint)
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Two lines; the text opens History, the icon copies it again.
    private func lastDictation(_ transcript: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Button { openWindow(.history) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("LAST DICTATION")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(VoxTheme.secondaryText)
                    Text(transcript)
                        .font(.callout)
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open in History")
            .accessibilityLabel("Last dictation: \(transcript). Open in History")
            Button { state.copyToClipboard(transcript) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(VoxIconButtonStyle())
                .help("Copy last dictation")
                .accessibilityLabel("Copy last dictation")
        }
    }

    private var statusText: String {
        switch state.status {
        case .idle: return "Ready"
        case .recording: return "Recording…"
        case .processing: return "Transcribing…"
        case .failed(let message): return message
        }
    }

    /// Quick switch between the two everyday destinations. "Keep in
    /// history" (and the CLI-only ones) show as neither selected; picking
    /// one here replaces it.
    private var outputBinding: Binding<OutputConfig.Destination> {
        Binding(
            get: {
                switch state.config.output.destination {
                case .autoPaste: return .autoPaste
                case .clipboard, .json, .stdout: return .clipboard
                case .none: return .none
                }
            },
            set: { newValue in
                state.save { $0.output.destination = newValue }
            }
        )
    }
}

/// Maps dBFS onto a bar so the user can tell the mic is actually picking them
/// up before they finish a sentence.
struct LevelMeter: View {
    let levelDB: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.1))
                Capsule()
                    .fill(VoxTheme.accent)
                    .frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: 6)
        .animation(.linear(duration: 0.08), value: fraction)
    }

    private var fraction: Double {
        // -60 dBFS (near-silence) to 0 dBFS (clipping).
        min(1, max(0, (levelDB + 60) / 60))
    }
}

/// Today's glance in one quiet line: words · WPM · streak ›, which opens
/// Insights. Sessions, the week's bars and "Mostly in" stay in Insights.
struct TodayLine: View {
    @ObservedObject var model: InsightsModel
    var open: () -> Void = {}

    var body: some View {
        let report = model.todayReport
        let words = InsightsFormat.number(report.today.words)
        let wpm = report.today.avgWpm.map { Int($0.rounded()) }
        let streak = report.streak.current
        let parts = ["Today \(words) words"] + (wpm.map { ["\($0) WPM"] } ?? [])
            + (streak > 1 ? ["\(streak)-day streak"] : [])
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.fill").font(.system(size: 10))
                Text(parts.joined(separator: " · ")).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11.5))
            .foregroundStyle(VoxTheme.secondaryText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open Insights")
        .accessibilityLabel(
            "Today: \(words) words" + (wpm.map { ", \($0) words per minute" } ?? "")
                + (streak > 1 ? ", \(streak)-day streak" : "") + ". Open Insights."
        )
    }
}
