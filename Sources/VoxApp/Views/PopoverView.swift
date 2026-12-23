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

            PillPicker(
                label: "Output",
                items: [(.autoPaste, "Paste"), (OutputConfig.Destination.clipboard, "Copy")],
                selection: outputBinding
            )
            .help("Paste into the frontmost app, or only copy to the clipboard")
            if state.config.output.destination == .autoPaste, !state.accessibilityGranted {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Pasting needs Accessibility access.")
                            .font(.caption)
                            .foregroundStyle(VoxTheme.warningText)
                        Button("Grant…") { state.requestAccessibility() }
                            .voxLink()
                            .font(.caption)
                    }
                    if state.grantRequested.contains(.accessibility) {
                        Text(PermissionSettingsPane.accessibility.alreadyListedHint)
                            .font(.caption)
                            .foregroundStyle(VoxTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            ModeMenuSection(
                config: state.config,
                app: state.lastExternalApp,
                pickedMode: pickBinding,
                setAppMode: { mode, app in state.setAppMode(mode, for: app) },
                removeAppMode: { state.removeAppMode(bundleId: $0) },
                openAppModes: { openWindow(.appModes) }
            )

            SendToSection(state: state)

            if state.config.insightsSettings.isEnabled {
                InsightsTodayCard(model: state.insights)
            }

            if let transcript = state.lastTranscript, !transcript.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("LAST DICTATION")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(VoxTheme.secondaryText)
                    Text(transcript)
                        .lineLimit(4)
                        .textSelection(.enabled)
                        .font(.callout)
                    Button("Copy again") { state.copyToClipboard(transcript) }
                        .voxLink()
                        .font(.caption)
                }
            }

            if state.config.hotkey.activation == .pressAndHold, !doubleTapHintDismissed {
                doubleTapHint
            }

            VStack(spacing: 1) {
                PopoverRow(title: "Open Vox", systemImage: "macwindow") { openWindow(nil) }
                PopoverRow(title: "History…", systemImage: VoxSection.history.systemImage) { openWindow(.history) }
                PopoverRow(title: "Insights…", systemImage: VoxSection.insights.systemImage) { openWindow(.insights) }
                PopoverRow(title: "Settings…", systemImage: VoxSection.general.systemImage) { openWindow(.general) }
                // Where a hidden pill comes back from.
                PopoverRow(
                    title: state.config.feedback.showsPill ? "Hide Vox pill" : "Show Vox pill",
                    systemImage: "capsule"
                ) { state.setPillShown(!state.config.feedback.showsPill) }
            }
            .padding(4)
            .voxInset()

            // No Clear history here: one click in a menu bar popover is too
            // easy to hit. It lives in Privacy & data, behind a confirmation.
            HStack {
                Spacer()
                Button("Quit Vox") { NSApp.terminate(nil) }
            }
            .voxLink(quiet: true)
            .font(.caption)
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

/// A menu-like row: icon, title, accent highlight on hover.
private struct PopoverRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage).frame(width: 18)
                    .foregroundStyle(hovering ? Color.white : VoxTheme.accentText)
                Text(title)
                Spacer()
            }
            .font(.system(size: 13))
            .foregroundStyle(hovering ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? VoxTheme.accent : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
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
