import SwiftUI
import VoxKit

/// The menu bar's Mode menu: one capsule chip that opens it.
///
/// It shows the mode the next dictation will use in the last app you were
/// in (`app`). Picking a different one applies to the next dictation only,
/// hotkey or Start, in that app and within `ModePick.lifetime` (switching to
/// another app drops it); "Always use … in <app>" makes it that app's rule in one
/// click. The default mode is set in the Modes or App modes pane.
///
/// Plain inputs (no `AppState`) so offscreen renders can show it.
struct ModeMenuSection: View {
    let config: VoxConfig
    let app: AppRef?
    @Binding var pickedMode: String?
    let setAppMode: (String, AppRef) -> Void
    let removeAppMode: (String) -> Void
    var openAppModes: () -> Void

    var body: some View {
        let resolution = resolve(picked: pickedMode)
        HStack(spacing: 2) {
            // The longest label that fits beside Paste/Copy: "Slack · email ·
            // next only", then "email · next only", then "email".
            ViewThatFits(in: .horizontal) {
                ForEach(chipTexts(resolution), id: \.self) { text in
                    chip(text, resolution: resolution)
                }
            }
            if resolution.reason == .picked {
                Button { pickedMode = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(VoxIconButtonStyle())
                    .help("Use \(appModeName)'s mode again")
                    .accessibilityLabel("Use \(appModeName)'s mode again")
            }
        }
    }

    func chipTexts(_ resolution: ModeResolution) -> [String] {
        ModeChipLabel.candidates(appName: app?.name, mode: resolution.mode, picked: resolution.reason == .picked)
    }

    private func chip(_ text: String, resolution: ModeResolution) -> some View {
        Menu {
            // Why this mode ("Slack's mode", "Next dictation in Slack only,
            // within 10 min"): visible when the menu opens, not only as the
            // chip's tooltip, which a keyboard user can't reach.
            Text(caption(resolution))
            Section(menuHeader) {
                Picker("Mode", selection: pickBinding) {
                    ForEach(config.modes, id: \.name) { mode in
                        Text(mode.name).tag(mode.name)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Divider()
            if let app, app.bundleID != nil {
                Toggle("Always use \(resolution.mode) in \(app.name ?? "this app")", isOn: alwaysBinding(app: app, mode: resolution.mode))
            }
            Button("Edit app modes…", action: openAppModes)
        } label: {
            Text(text).lineLimit(1)
        }
        .voxMenuCapsule()
        .help(caption(resolution))
        .accessibilityLabel(accessibilityText(resolution))
    }

    private var appModeName: String { app?.name ?? "the default" }

    private var menuHeader: String {
        app?.name.map { "Mode for the next dictation in \($0)" } ?? "Mode for the next dictation"
    }

    private func accessibilityText(_ resolution: ModeResolution) -> String {
        "\(menuHeader): \(resolution.mode)" + (resolution.reason == .picked ? ", next dictation only" : "")
    }

    private func resolve(picked: String?) -> ModeResolution {
        ModeResolution.resolve(config: config, picked: picked, appBundleId: app?.bundleID)
    }

    private func caption(_ resolution: ModeResolution) -> String {
        switch resolution.reason {
        case .picked:
            let minutes = Int(ModePick.lifetime / 60)
            if let name = app?.name { return "Next dictation in \(name) only, within \(minutes) min" }
            return "Next dictation only, within \(minutes) min"
        case .appRule(let rule): return "\(rule.appName ?? app?.name ?? "This app")'s mode"
        case .defaultMode: return "Default mode"
        }
    }

    /// Picking the mode the app would get anyway clears the pick.
    private var pickBinding: Binding<String> {
        Binding(
            get: { resolve(picked: pickedMode).mode },
            set: { newValue in
                pickedMode = newValue.caseInsensitiveCompare(resolve(picked: nil).mode) == .orderedSame ? nil : newValue
            }
        )
    }

    /// On when the app's rule is the mode shown; turning it off removes the
    /// rule (the app goes back to the default mode).
    private func alwaysBinding(app: AppRef, mode: String) -> Binding<Bool> {
        Binding(
            get: { config.appModeRule(for: app.bundleID)?.mode.caseInsensitiveCompare(mode) == .orderedSame },
            set: { on in
                if on {
                    setAppMode(mode, app)
                } else if let bundleId = app.bundleID {
                    removeAppMode(bundleId)
                }
            }
        )
    }
}
