import AppKit
import SwiftUI
import VoxCore
import VoxKit

struct PopoverView: View {
    @ObservedObject var state: AppState
    let openSettings: () -> Void
    var openInsights: () -> Void = {}
    /// One-time hint for configs from before hold-or-double-tap existed,
    /// which keep press-and-hold rather than switching silently.
    @AppStorage("doubleTapHintDismissed") private var doubleTapHintDismissed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            HStack(spacing: 8) {
                Button(action: { state.toggleDictation() }) {
                    Label(
                        state.status == .recording ? "Stop" : "Start dictation",
                        systemImage: state.status == .recording ? "stop.fill" : "mic.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.status == .processing)
            }

            if state.status == .recording {
                LevelMeter(levelDB: state.inputLevelDB)
            }

            Picker("Output", selection: outputBinding) {
                Text("Paste").tag(OutputConfig.Destination.autoPaste)
                Text("Copy").tag(OutputConfig.Destination.clipboard)
            }
            .pickerStyle(.segmented)
            .help("Paste into the frontmost app, or only copy to the clipboard")
            if state.config.output.destination == .autoPaste, !OutputRouter.hasAccessibilityPermission {
                HStack {
                    Text("Pasting needs Accessibility access.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("Grant…") { OutputRouter.promptForAccessibilityPermission() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }

            Picker("Mode", selection: modeBinding) {
                ForEach(state.config.modes, id: \.name) { mode in
                    Text(mode.name).tag(mode.name)
                }
            }

            if state.config.insightsSettings.isEnabled {
                InsightsTodayCard(model: state.insights, openInsights: openInsights)
            }

            if let transcript = state.lastTranscript, !transcript.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Last transcript").font(.caption).foregroundStyle(.secondary)
                    Text(transcript)
                        .lineLimit(4)
                        .textSelection(.enabled)
                        .font(.callout)
                    Button("Copy again") { state.copyToClipboard(transcript) }
                        .buttonStyle(.link)
                }
            }

            if state.config.hotkey.activation == .pressAndHold, !doubleTapHintDismissed {
                doubleTapHint
            }

            Divider()

            HStack {
                Button("Settings…", action: openSettings)
                Spacer()
                Button("Clear history") { state.clearHistory() }
                    .disabled(state.history.isEmpty)
            }
            .buttonStyle(.link)

            Button("Quit Vox") { NSApp.terminate(nil) }
                .buttonStyle(.link)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 320)
    }

    private var doubleTapHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("New: double-tap the shortcut to record hands-free")
                .font(.callout.weight(.semibold))
            Text("Keep holding it for push-to-talk as now; tap it twice to lock recording on until the next press.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Turn it on") {
                    state.save { $0.hotkey.activation = .holdOrDoubleTap }
                    doubleTapHintDismissed = true
                }
                Button("Not now") { doubleTapHintDismissed = true }
                    .buttonStyle(.link)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(statusText).font(.headline)
                Text("\(state.config.model) · \(HotkeyManager.displayString(state.config.hotkey))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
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

    private var modeBinding: Binding<String> {
        Binding(
            get: { state.config.defaultMode },
            set: { newValue in
                state.save { $0.defaultMode = newValue }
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
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.accentColor)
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
