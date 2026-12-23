import AppKit
import ServiceManagement
import SwiftUI
import VoxCore
import VoxKit

struct OutputPane: View {
    @ObservedObject var state: AppState

    var body: some View {
        VoxPane(title: "Output") {
            SettingsCard("Destination") {
                LabeledContent("After dictating") {
                    PillPicker(
                        label: "After dictating",
                        items: [(.autoPaste, "Paste"), (.clipboard, "Copy"), (OutputConfig.Destination.none, "Keep in history")],
                        selection: destinationBinding
                    )
                }
                Text(destinationHelp)
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                if state.config.output.destination == .autoPaste {
                    Toggle("Restore my previous clipboard after pasting", isOn: restoreClipboardBinding)
                }
                if state.config.output.destination == .autoPaste, !state.accessibilityGranted {
                    HStack {
                        Text("Auto-paste needs Accessibility permission.")
                            .font(.caption)
                            .foregroundStyle(VoxTheme.warningText)
                        Button("Grant…") { state.requestAccessibility() }
                    }
                    if state.grantRequested.contains(.accessibility) {
                        Text(PermissionSettingsPane.accessibility.alreadyListedHint)
                            .font(.caption)
                            .foregroundStyle(VoxTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SettingsCard("History") {
                Text("Transcript history and how much of it Vox keeps are in Privacy & data.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            }
        }
        .onAppear { state.refreshPermissions() }
    }

    private var destinationBinding: Binding<OutputConfig.Destination> {
        Binding(
            get: {
                // stdout/json are CLI-only; show them as clipboard in the app.
                switch state.config.output.destination {
                case .stdout, .json: return .clipboard
                default: return state.config.output.destination
                }
            },
            set: { newValue in
                state.save { $0.output.destination = newValue }
            }
        )
    }

    private var destinationHelp: String {
        switch destinationBinding.wrappedValue {
        case .autoPaste: return "Types the transcript into the app you're in (⌘V). Needs Accessibility access."
        case .none: return "Saved to the session history only; the clipboard isn't touched."
        default: return "Copies the transcript to the clipboard for you to paste."
        }
    }

    private var restoreClipboardBinding: Binding<Bool> {
        Binding(
            get: { state.config.output.restoresClipboardAfterPaste },
            set: { newValue in
                state.save { $0.output.restoreClipboardAfterPaste = newValue }
            }
        )
    }
}
