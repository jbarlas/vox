import AppKit
import ServiceManagement
import SwiftUI
import VoxCore
import VoxKit

struct GeneralPane: View {
    @ObservedObject var state: AppState
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var downloadingModel: String?

    var body: some View {
        VoxPane(title: "General") {
            SettingsCard("Transcription") {
                LabeledContent("Model") {
                    Picker("Model", selection: binding(\.model)) {
                        ForEach(ModelCatalog.all, id: \.id) { model in
                            Text("\(model.id) — \(sizeLabel(model))").tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if let downloadingModel {
                    Text("Downloading \(downloadingModel)…").font(.caption).foregroundStyle(
                        VoxTheme.secondaryText)
                } else if !modelInstalled {
                    HStack {
                        Text("Not downloaded yet.").font(.caption).foregroundStyle(VoxTheme.secondaryText)
                        Button("Download now") { download() }
                    }
                }
                LabeledContent("Language") {
                    Picker("Language", selection: languageBinding) {
                        Text("Auto-detect").tag("auto")
                        Text("English").tag("en")
                        Text("Spanish").tag("es")
                        Text("French").tag("fr")
                        Text("German").tag("de")
                        Text("Portuguese").tag("pt")
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }

            SettingsCard("Hotkey") {
                Toggle("Enable global hotkey", isOn: binding(\.hotkey.enabled))
                LabeledContent("Shortcut") {
                    HotkeyRecorderButton(state: state)
                }
                LabeledContent("Activation") {
                    Picker("Activation", selection: activationBinding) {
                        Text("Hold, or double-tap to lock").tag(HotkeyConfig.Activation.holdOrDoubleTap)
                        Text("Press and hold").tag(HotkeyConfig.Activation.pressAndHold)
                        Text("Toggle").tag(HotkeyConfig.Activation.toggle)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Text(activationHelp)
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            }

            MicrophoneSection(state: state)

            SettingsCard("Recording") {
                LabeledContent("Max duration") {
                    Stepper(
                        "\(Int(state.config.recording.maxDurationSeconds))s",
                        value: binding(\.recording.maxDurationSeconds),
                        in: 5...900,
                        step: 5
                    )
                }
                Toggle("Stop on silence", isOn: silenceEnabledBinding)
                if state.config.recording.silenceTimeoutSeconds != nil {
                    LabeledContent("Silence timeout") {
                        Stepper(
                            String(format: "%.1fs", silenceTimeoutBinding.wrappedValue),
                            value: silenceTimeoutBinding,
                            in: 0.5...10,
                            step: 0.5
                        )
                    }
                    LabeledContent("Silence threshold") {
                        Stepper(
                            "\(Int(silenceThresholdBinding.wrappedValue)) dBFS",
                            value: silenceThresholdBinding,
                            in: -80...(-20),
                            step: 1
                        )
                    }
                    Text(
                        "Recording stops once the input stays below the threshold for the "
                            + "timeout. A less negative threshold (e.g. -35) treats quieter "
                            + "trailing sound as speech, so it takes longer to count as silence."
                    )
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                }
            }

            FeedbackSettings(state: state)

            SettingsCard {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { enabled in setLaunchAtLogin(enabled) }
            }
        }
    }

    private var modelInstalled: Bool {
        guard let model = state.config.resolvedModel else { return false }
        return ModelManager().isInstalled(model)
    }

    private func sizeLabel(_ model: WhisperModel) -> String {
        model.approximateSizeMB >= 1024
            ? String(format: "%.1f GB", Double(model.approximateSizeMB) / 1024)
            : "\(model.approximateSizeMB) MB"
    }

    private func download() {
        guard let model = state.config.resolvedModel else { return }
        downloadingModel = model.id
        Task {
            _ = try? await ModelManager().ensureAvailable(model)
            downloadingModel = nil
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("Vox: could not update launch-at-login: \(error.localizedDescription)")
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private var languageBinding: Binding<String> {
        Binding(
            get: { state.config.language ?? "auto" },
            set: { newValue in
                state.save { $0.language = newValue == "auto" ? nil : newValue }
            }
        )
    }

    private var activationBinding: Binding<HotkeyConfig.Activation> {
        binding(\.hotkey.activation)
    }

    private var activationHelp: String {
        switch state.config.hotkey.activation {
        case .holdOrDoubleTap:
            return "Hold the shortcut while you talk and let go to transcribe. "
                + "Double-tap it to keep recording hands-free (a lock shows in the HUD); "
                + "press it again to stop."
        case .pressAndHold:
            return "Records only while the shortcut is held."
        case .toggle:
            return "Press once to start, again to stop."
        }
    }

    private var silenceEnabledBinding: Binding<Bool> {
        Binding(
            get: { state.config.recording.silenceTimeoutSeconds != nil },
            set: { enabled in
                state.save { $0.recording.silenceTimeoutSeconds = enabled ? 2.0 : nil }
            }
        )
    }

    private var silenceTimeoutBinding: Binding<Double> {
        Binding(
            get: { state.config.recording.silenceTimeoutSeconds ?? 2.0 },
            set: { newValue in
                state.save { $0.recording.silenceTimeoutSeconds = newValue }
            }
        )
    }

    private var silenceThresholdBinding: Binding<Double> {
        binding(\.recording.silenceThresholdDB)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<VoxConfig, Value>) -> Binding<Value> {
        Binding(
            get: { state.config[keyPath: keyPath] },
            set: { newValue in
                state.save { $0[keyPath: keyPath] = newValue }
            }
        )
    }
}

/// Picks `recording.input_device_uid` from the inputs CoreAudio currently
/// lists, refreshed live as devices connect and the defaults change.
private struct MicrophoneSection: View {
    @ObservedObject var state: AppState
    @StateObject private var devices = DeviceList()

    /// Tag for "follow the system default", which `inputDeviceUID` stores as nil.
    private static let systemDefaultTag = ""

    var body: some View {
        SettingsCard("Microphone") {
            if state.microphoneDenied {
                HStack {
                    Text("Vox can't record: Microphone access is off.")
                        .font(.caption)
                        .foregroundStyle(VoxTheme.warningText)
                    Button("Open Settings…") { state.requestMicrophone() }
                }
                if state.grantRequested.contains(.microphone) {
                    Text(PermissionSettingsPane.microphone.alreadyListedHint)
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                }
            }
            LabeledContent("Input") {
                Picker("Input", selection: inputBinding) {
                    Text("System default (\(devices.defaultInputName ?? "none"))")
                        .tag(Self.systemDefaultTag)
                    ForEach(devices.inputs, id: \.uid) { device in
                        Text(device.name).tag(device.uid)
                    }
                    if let configured = state.config.recording.inputDeviceUID,
                        !devices.inputs.contains(where: { $0.uid == configured })
                    {
                        Text("\(configured) (not connected)").tag(configured)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if state.config.recording.inputDeviceUID == nil {
                Toggle(
                    "Use the built-in mic instead of Bluetooth headphones",
                    isOn: preferBuiltInBinding
                )
                Text(
                    "Recording from a Bluetooth headset's mic switches it to a low quality "
                        + "call mode, which interrupts anything playing through it. Ignored "
                        + "while the lid is closed."
                )
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
            }
            LabeledContent("Next recording uses") {
                Text(devices.nextRecordingName)
            }
            .help("Based on the devices connected now. Checked again when each recording starts.")
        }
        .onAppear {
            devices.update(recording: state.config.recording)
            state.refreshPermissions()
        }
        .onChange(of: state.config.recording) { devices.update(recording: $0) }
    }

    private var inputBinding: Binding<String> {
        Binding(
            get: { state.config.recording.inputDeviceUID ?? Self.systemDefaultTag },
            set: { newValue in
                state.save {
                    $0.recording.inputDeviceUID = newValue == Self.systemDefaultTag ? nil : newValue
                }
            }
        )
    }

    private var preferBuiltInBinding: Binding<Bool> {
        Binding(
            get: { state.config.recording.preferBuiltInMicOverBluetooth },
            set: { newValue in state.save { $0.recording.preferBuiltInMic = newValue } }
        )
    }
}

/// The current inputs and the choice the next recording would make, kept on
/// the main actor so the view reads stored values instead of querying the HAL
/// on every redraw.
@MainActor
private final class DeviceList: ObservableObject {
    @Published private(set) var inputs: [AudioDeviceInfo] = []
    @Published private(set) var defaultInputUID: String?
    @Published private(set) var nextRecordingName = ""
    private var snapshot: AudioSnapshot?
    private var recording = RecordingConfig.default
    private var observer: AudioDevices.ChangeObserver?
    private var screenObserver: NSObjectProtocol?

    init() {
        reload()
        observer = AudioDevices.observeChanges { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
        // Closing or opening a MacBook lid changes the displays but not the
        // audio devices, and it decides whether the built-in mic is usable.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    var defaultInputName: String? {
        inputs.first { $0.uid == defaultInputUID }?.name
    }

    func update(recording: RecordingConfig) {
        self.recording = recording
        recompute()
    }

    private func reload() {
        let snapshot = AudioDevices.snapshot()
        self.snapshot = snapshot
        inputs = snapshot.devices.filter(\.hasInput)
        defaultInputUID = snapshot.defaultInputUID
        recompute()
    }

    private func recompute() {
        guard let snapshot else { return }
        let choice = InputDeviceSelection.choose(config: recording, snapshot: snapshot)
        let uid = AudioDevices.effectiveInputUID(for: choice, defaultInputUID: snapshot.defaultInputUID)
        let name = snapshot.device(uid)?.name ?? uid ?? "none"
        nextRecordingName = choice.reason == .builtInOverBluetooth ? "\(name) (avoiding Bluetooth)" : name
    }
}

/// Captures the next key chord pressed while "Record new shortcut…" is
/// active and writes it straight to `hotkey.key_code`/`hotkey.modifiers`, in
/// place of editing them by hand with `vox config set`.
private struct HotkeyRecorderButton: View {
    @ObservedObject var state: AppState
    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var warning: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Text(
                    isRecording
                        ? "Press the new shortcut… (Esc to cancel)"
                        : HotkeyManager.displayString(state.config.hotkey)
                )
                .foregroundStyle(isRecording ? VoxTheme.secondaryText : Color.primary)
                Button(isRecording ? "Cancel" : "Record new shortcut…") {
                    isRecording ? stopRecording() : startRecording()
                }
            }
            if let warning {
                Text(warning).font(.caption).foregroundStyle(VoxTheme.warningText)
            }
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        warning = nil
        isRecording = true
        // A local monitor only sees events aimed at this app, so it can't
        // capture a chord already claimed globally by something else — but it
        // needs no Accessibility/Input Monitoring permission, unlike a global
        // tap, and the actual hotkey is still registered globally afterward
        // via Carbon in HotkeyManager.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event)
            return nil
        }
    }

    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        isRecording = false
    }

    private func handle(_ event: NSEvent) {
        // kVK_Escape, with no modifier required: always cancels.
        if event.keyCode == 53 {
            stopRecording()
            return
        }
        let modifiers = HotkeyManager.modifierNames(event.modifierFlags)
        guard !modifiers.isEmpty else {
            warning = "Include at least one modifier key (⌃⌥⇧⌘)."
            return
        }
        state.save {
            $0.hotkey.keyCode = event.keyCode
            $0.hotkey.modifiers = modifiers
        }
        stopRecording()
    }
}

private struct FeedbackSettings: View {
    @ObservedObject var state: AppState

    var body: some View {
        Group {
            SettingsCard("Sounds") {
                Toggle("Play sounds", isOn: binding(\.feedback.soundsEnabled))
                Group {
                    soundPicker("Recording starts", keyPath: \.feedback.startSound)
                    soundPicker("Recording stops", keyPath: \.feedback.stopSound)
                    soundPicker("Dictation is ready", keyPath: \.feedback.doneSound)
                    soundPicker("Something fails", keyPath: \.feedback.errorSound)
                }
                .disabled(!state.config.feedback.soundsEnabled)
            }

            SettingsCard("On screen") {
                Toggle(
                    "Show waveform at the top of the screen", isOn: binding(\.feedback.showOverlay))
                    .disabled(state.config.feedback.showsPill)
                Text(
                    state.config.feedback.showsPill
                        ? "The Vox pill shows recording while it's on."
                        : "A click-through strip under the menu bar showing the microphone input while recording."
                )
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)

                Toggle("Show the Vox pill", isOn: pillBinding)
                Text(
                    "A small pill that stays on screen in every app and Space. Hover it to start dictating; drag it anywhere, and on a side edge it turns vertical. After each dictation it shows what was pasted for a few seconds. Right-click it to hide it, or bring it back from the menu bar."
                )
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)

                if state.config.feedback.showsPill || state.config.livePreviewSettings.isEnabled {
                    Toggle("Show dictated text in screen shares and recordings", isOn: captureBinding)
                    Text(
                        state.config.feedback.showsTextInScreenCapture
                            ? "The text bubbles appear in screen shares, screenshots and recordings, like any window. Some meeting apps capture them either way."
                            : "Off: the text bubbles are left out of screen shares, screenshots and your own recordings; only you see them. The pill itself still shows. Some meeting apps may capture them anyway."
                    )
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                }
            }

            LivePreviewSettings(state: state)
        }
    }

    private var captureBinding: Binding<Bool> {
        Binding(
            get: { state.config.feedback.showsTextInScreenCapture },
            set: { newValue in state.save { $0.feedback.showTextInScreenCapture = newValue } }
        )
    }

    private var pillBinding: Binding<Bool> {
        Binding(
            get: { state.config.feedback.showsPill },
            set: { newValue in state.save { $0.feedback.showPill = newValue } }
        )
    }

    private func soundPicker(
        _ label: String,
        keyPath: WritableKeyPath<VoxConfig, String?>
    ) -> some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
            Picker(label, selection: soundBinding(keyPath)) {
                Text("None").tag("")
                ForEach(FeedbackConfig.systemSoundNames, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .labelsHidden()
            .fixedSize()
            Button {
                if let name = state.config[keyPath: keyPath] { NSSound(named: name)?.play() }
            } label: {
                Image(systemName: "play.circle")
            }
            .buttonStyle(VoxIconButtonStyle())
            .accessibilityLabel("Play sound")
            .disabled(state.config[keyPath: keyPath] == nil)
            }
        }
    }

    private func soundBinding(_ keyPath: WritableKeyPath<VoxConfig, String?>) -> Binding<String> {
        Binding(
            get: { state.config[keyPath: keyPath] ?? "" },
            set: { newValue in
                state.save { $0[keyPath: keyPath] = newValue.isEmpty ? nil : newValue }
            }
        )
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<VoxConfig, Value>) -> Binding<Value> {
        Binding(
            get: { state.config[keyPath: keyPath] },
            set: { newValue in
                state.save { $0[keyPath: keyPath] = newValue }
            }
        )
    }
}

/// Live preview: off by default. Its model is never downloaded on its own;
/// this card offers the download.
private struct LivePreviewSettings: View {
    @ObservedObject var state: AppState
    @State private var downloading = false
    @State private var downloadError: String?

    private var settings: LivePreviewConfig { state.config.livePreviewSettings }
    private var model: WhisperModel? {
        settings.resolvedModel(language: state.config.language, physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }
    private var installed: Bool { model.map { ModelManager(paths: state.paths).isInstalled($0) } ?? false }
    private var hasAnchor: Bool { state.config.feedback.showsPill || state.config.feedback.showOverlay }

    var body: some View {
        SettingsCard("Live preview") {
            Toggle("Show my words while I speak", isOn: binding(\.enabled))
            Text(
                "A bubble by the pill (or the waveform) shows a quick draft as you talk. When you stop, Vox's full transcription replaces it, then your mode's cleanup. The draft is never pasted or saved."
            )
            .font(.caption)
            .foregroundStyle(VoxTheme.secondaryText)
            if settings.isEnabled {
                status
            }
        }
    }

    @ViewBuilder private var status: some View {
        if !hasAnchor {
            Text("Turn on the waveform or the Vox pill: the preview shows next to one of them.")
                .font(.caption)
                .foregroundStyle(VoxTheme.warningText)
        } else if let model {
            if downloading {
                Text("Downloading \(model.id)…").font(.caption).foregroundStyle(VoxTheme.secondaryText)
            } else if !installed {
                HStack {
                    Text("The preview uses its own small model, \(model.id) (\(model.approximateSizeMB) MB).")
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                    Button("Download") { download(model) }
                }
            } else {
                Text("Uses \(model.id) alongside your main model, loaded only while you dictate. Paused in Low Power Mode or when the Mac is hot.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            }
            if let downloadError {
                Text(downloadError).font(.caption).foregroundStyle(VoxTheme.warningText)
            }
        } else {
            Text("Live preview is English-only for now: set the language to English to use it.")
                .font(.caption)
                .foregroundStyle(VoxTheme.warningText)
        }
    }

    private func download(_ model: WhisperModel) {
        downloading = true
        downloadError = nil
        Task { @MainActor in
            do {
                _ = try await ModelManager(paths: state.paths).ensureAvailable(model)
            } catch {
                downloadError = (error as? VoxError)?.message ?? error.localizedDescription
            }
            downloading = false
        }
    }

    private func binding(_ keyPath: WritableKeyPath<LivePreviewConfig, Bool?>) -> Binding<Bool> {
        Binding(
            get: { state.config.livePreviewSettings[keyPath: keyPath] ?? false },
            set: { newValue in
                state.save {
                    var preview = $0.livePreviewSettings
                    preview[keyPath: keyPath] = newValue
                    $0.livePreview = preview
                }
            }
        )
    }
}
