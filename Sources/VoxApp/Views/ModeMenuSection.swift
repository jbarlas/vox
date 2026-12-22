import SwiftUI
import VoxKit

/// The menu bar's Mode menu.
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
        VStack(alignment: .leading, spacing: 4) {
            Picker(app?.name.map { "Mode in \($0)" } ?? "Mode", selection: pickBinding) {
                ForEach(config.modes, id: \.name) { mode in
                    Text(mode.name).tag(mode.name)
                }
            }
            HStack(spacing: 6) {
                Text(caption(resolution)).font(.caption).foregroundStyle(.secondary)
                if resolution.reason == .picked {
                    Button("Reset") { pickedMode = nil }
                        .buttonStyle(.link).font(.caption)
                }
            }
            if let app, app.bundleID != nil {
                Toggle(isOn: alwaysBinding(app: app, mode: resolution.mode)) {
                    Text("Always use \(resolution.mode) in \(app.name ?? "this app")")
                }
                .toggleStyle(.checkbox)
                .help("Makes this the mode for \(app.name ?? "this app") whenever you dictate there")
            }
            Button("Edit app modes…", action: openAppModes)
                .buttonStyle(.link).font(.caption)
        }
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
