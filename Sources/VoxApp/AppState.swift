import AppKit
import Combine
import Foundation
import VoxCore
import VoxKit

/// Everything the menu bar UI observes, and the only place the app kicks off a
/// dictation. The pipeline itself is shared with the CLI.
@MainActor
final class AppState: ObservableObject {
    enum Status: Equatable {
        case idle
        case recording
        case processing
        case failed(String)

        var isBusy: Bool { self == .recording || self == .processing }
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var lastTranscript: String?
    @Published private(set) var inputLevelDB: Double = -160
    @Published private(set) var history: [SessionEntry] = []
    @Published var config: VoxConfig
    /// Non-nil when the config file on disk could not be read, in which case
    /// `config` holds defaults that have deliberately not been written back.
    @Published private(set) var configLoadError: String?

    /// A mode picked in the menu bar for the next dictation only. Cleared
    /// when that dictation starts; `nil` lets the app rule or default decide.
    @Published var pickedMode: String?
    /// The last app other than Vox that was in front: what a menu-bar
    /// dictation pastes into, and what the Mode menu's "Always use" offers.
    @Published private(set) var lastExternalApp: AppRef?
    private var activationObserver: NSObjectProtocol?

    /// Called after a config save so the hotkey registration can follow.
    var onConfigChange: ((VoxConfig) -> Void)?

    private let paths: VoxPaths
    private let store: ConfigStore
    private let sessionHistory: SessionHistory
    /// Held across runs so the model stays resident on the GPU between
    /// dictations.
    private let engine = WhisperEngine()
    private let feedback: FeedbackPlayer
    private let overlay = RecordingOverlayController()
    private var pipeline: DictationPipeline?
    private let dictationLifecycle = DictationLifecycle()
    private var activation: HotkeyActivationMachine
    private var tapTimeout: DispatchWorkItem?
    private let insightsStore: InsightsStore
    /// Everything the Insights views show. Created once in `init`.
    private(set) var insights: InsightsModel!

    /// `tracksApps: false` (offscreen renders) leaves `lastExternalApp` nil
    /// rather than showing whatever app is in front on this Mac.
    init(paths: VoxPaths = VoxPaths(), tracksApps: Bool = true) {
        let store = ConfigStore(paths: paths)
        var loadError: String?
        var config: VoxConfig
        do {
            config = try store.load()
        } catch {
            config = VoxConfig()
            loadError =
                (error as? VoxError)?.message ?? error.localizedDescription
        }
        self.paths = paths
        self.store = store
        self.config = config
        self.configLoadError = loadError
        self.feedback = FeedbackPlayer(config: config.feedback)
        self.activation = HotkeyActivationMachine(activation: config.hotkey.activation)
        self.sessionHistory = SessionHistory(
            paths: paths,
            limit: config.output.sessionHistoryLimit
        )
        self.insightsStore = InsightsStore(paths: paths)
        if let loadError {
            status = .failed(loadError)
        }
        refreshHistory()
        insights = InsightsModel(
            paths: paths,
            loadConfig: { [weak self] in self?.config ?? VoxConfig() },
            saveConfig: { [weak self] mutate in self?.save(mutate) },
            isDictating: { [weak self] in self?.status.isBusy ?? false }
        )
        insights.launch()
        guard tracksApps else { return }
        lastExternalApp = NSWorkspace.shared.frontmostApplication.flatMap(Self.externalApp)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let ref = Self.externalApp(app)
            else { return }
            MainActor.assumeIsolated { self?.lastExternalApp = ref }
        }
    }

    /// An app the text could be pasted into: not Vox, and a regular app.
    /// System processes that briefly take focus (loginwindow after an
    /// unlock, the screenshot UI) are skipped, so they don't replace the
    /// app the user was actually in.
    nonisolated static func externalApp(_ app: NSRunningApplication) -> AppRef? {
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            app.activationPolicy == .regular, app.bundleIdentifier != nil
        else { return nil }
        return AppRef(bundleID: app.bundleIdentifier, name: app.localizedName)
    }

    // MARK: - App modes

    /// Makes `mode` the rule for `app`, and drops a pending pick (the rule
    /// now gives the same answer).
    func setAppMode(_ mode: String, for app: AppRef) {
        guard let bundleId = app.bundleID else { return }
        if save({ try $0.setAppMode(bundleId: bundleId, appName: app.name, mode: mode) }) == nil {
            pickedMode = nil
        }
    }

    func removeAppMode(bundleId: String) {
        save { $0.removeAppMode(bundleId: bundleId) }
    }

    /// Apps dictated into in the last `days` days, most first, from the
    /// Insights log (empty when Insights is off or nothing has an app).
    func dictatedApps(days: Double = 30) -> [AppUsage] {
        AppUsage.ranked(insightsStore.rows(), since: Date().addingTimeInterval(-days * 86_400))
    }

    // MARK: - Config

    /// Applies one change on top of whatever is on disk *right now*, not on
    /// top of `config` (which can be stale the moment something outside this
    /// process — `vox config set`, most likely — has touched the file since
    /// this app last loaded or saved it). Saving the in-memory snapshot
    /// wholesale would silently discard that outside change.
    ///
    /// Returns the message of whatever went wrong, for a caller (Settings)
    /// that has somewhere better to show a rejected edit than the menu bar.
    @discardableResult
    func save(_ mutate: (inout VoxConfig) throws -> Void) -> String? {
        do {
            // Defaults must not quietly replace a config we only failed to
            // parse. Re-read first: if the file was repaired externally since
            // launch, load it and keep the user's settings; only quarantine a
            // file that is still unreadable. The whole re-read/mutate/write
            // runs under the cross-process lock so a `vox config set` racing
            // this cannot be read stale and then overwritten.
            let fresh: VoxConfig = try store.withLock {
                var fresh: VoxConfig
                if configLoadError != nil {
                    if let repaired = try? store.load() {
                        fresh = repaired
                        configLoadError = nil
                    } else {
                        try store.quarantineUnreadableFile()
                        configLoadError = nil
                        fresh = config
                    }
                } else {
                    fresh = (try? store.load()) ?? config
                }
                try mutate(&fresh)
                try store.save(fresh)
                return fresh
            }
            config = fresh
            feedback.config = fresh.feedback
            activation.activation = fresh.hotkey.activation
            onConfigChange?(fresh)
            insights?.configDidChange(fresh)
            return nil
        } catch {
            let message = voxMessage(for: error)
            status = .failed(message)
            return message
        }
    }

    func reloadConfig() {
        do {
            let loaded = try store.load()
            config = loaded
            feedback.config = loaded.feedback
            activation.activation = loaded.hotkey.activation
            configLoadError = nil
            insights?.configDidChange(loaded)
        } catch {
            configLoadError = voxMessage(for: error)
        }
    }

    // MARK: - Hotkey

    /// `time` is the key event's own timestamp on the `systemUptime` clock.
    func hotkeyPressed(at time: TimeInterval) {
        perform(activation.press(at: time))
    }

    func hotkeyReleased(at time: TimeInterval) {
        perform(activation.release(at: time))
    }

    /// The app in front when a dictation starts, or `nil` when that is Vox
    /// itself (a popover-started dictation).
    static func frontmostApp() -> AppRef? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return nil }
        return AppRef(bundleID: app.bundleIdentifier, name: app.localizedName)
    }

    /// The popover button and the status item's right-click land here with
    /// the defaults: source `popover`, no app (Vox itself is frontmost).
    func toggleDictation(source: InsightsSource = .popover, app: AppRef? = nil) {
        if status == .recording {
            stopDictation()
        } else if status == .idle || isFailed {
            insights.dictationWillStart()
            if startDictation(source: source, app: app) { activation.dictationStartedElsewhere() }
        }
    }

    private func perform(_ actions: [HotkeyActivationMachine.Action]) {
        for action in actions {
            switch action {
            case .start:
                // Before anything else: a background analysis must give the
                // GPU back to whisper.cpp, and the frontmost app must be read
                // before Vox's own HUD can appear.
                insights.dictationWillStart()
                // Busy transcribing the previous one: the press did nothing,
                // so its release must not stop anything either.
                if !startDictation(source: .hotkey, app: Self.frontmostApp()) { activation.recordingEnded() }
            case .stop:
                stopDictation()
            case .cancel:
                tapTimeout?.cancel()
                pipeline?.cancelRecording()
            case .locked:
                tapTimeout?.cancel()
                overlay.send(.recordingLocked)
            case .scheduleTapTimeout(let delay):
                tapTimeout?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.perform(self.activation.tapWindowElapsed(at: ProcessInfo.processInfo.systemUptime))
                }
                tapTimeout = work
                // A hair late, so the elapsed check never lands just short of
                // the deadline.
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.01, execute: work)
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    // MARK: - Dictation

    func runHUDDemo() {
        if let directory = HUDSnapshots.directory {
            HUDSnapshots.run(on: overlay, into: directory)
        } else {
            HUDDemo.run(on: overlay)
        }
    }

    func prepareToTerminate(whenReady: @escaping () -> Void) -> Bool {
        dictationLifecycle.requestTermination(whenReady: whenReady)
    }

    @discardableResult
    func startDictation(modeName: String? = nil, source: InsightsSource = .popover, app: AppRef? = nil) -> Bool {
        guard dictationLifecycle.canStart else { return false }
        let startedAt = Date()
        // A menu-bar pick counts for this one dictation. A menu-bar start
        // (no app) uses the rule of the app it will paste into.
        let resolution = ModeResolution.resolve(
            config: config, picked: modeName ?? pickedMode, appBundleId: (app ?? lastExternalApp)?.bundleID
        )
        pickedMode = nil
        let requestedMode = resolution.mode
        let pipeline = DictationPipeline(config: config, paths: paths, engine: engine)
        self.pipeline = pipeline
        status = .recording
        inputLevelDB = -160
        feedback.playStart()
        if config.feedback.showOverlay { overlay.begin() }
        warmLLMIfNeeded(modeName: requestedMode)

        dictationLifecycle.start { [weak self] in
            guard let self else { return }
            do {
                let result = try await pipeline.run(
                    options: DictationPipeline.Options(modeName: requestedMode),
                    onStage: { stage in
                        Task { @MainActor [weak self] in self?.apply(stage: stage) }
                    },
                    onLevel: { level in
                        Task { @MainActor [weak self] in self?.apply(level: level) }
                    }
                )
                self.finish(with: result, source: source, app: app)
            } catch {
                self.fail(with: error, startedAt: startedAt, mode: requestedMode, app: app)
            }
            self.pipeline = nil
            self.activation.recordingEnded()
        }
        return true
    }

    /// Loads the mode's model while the user is still talking, so an
    /// unloaded local model costs nothing extra after they stop. Loopback
    /// endpoints only; a no-op for anything that isn't Ollama.
    private func warmLLMIfNeeded(modeName: String) {
        guard config.llm.warmOnHotkey ?? true,
            let mode = config.mode(named: modeName), mode.kind == .llm
        else { return }
        let effective = config.llm.effective(for: mode)
        guard effective.isLoopbackEndpoint else { return }
        Task.detached(priority: .utility) {
            await OllamaControl.preload(config: effective)
        }
    }

    func stopDictation() {
        pipeline?.stopRecording()
    }

    private func apply(level: Double) {
        inputLevelDB = level
        overlay.update(levelDB: level)
    }

    private func apply(stage: DictationPipeline.Stage) {
        switch stage {
        case .recording:
            status = .recording
            overlay.send(.recordingStarted(at: Date()))
            if activation.isLocked { overlay.send(.recordingLocked) }
        case .transcribing, .processingMode:
            // The stop chime belongs here, not in `stopDictation()`: a
            // recording also ends on silence or the duration cap.
            if status != .processing {
                feedback.playStop()
                tapTimeout?.cancel()
                activation.recordingEnded()
            }
            status = .processing
            overlay.send(.transcriptionStarted)
        case .awaitingLLM(let mode, let model):
            overlay.send(.llmRequestStarted(mode: mode, model: model, at: Date()))
        case .finished:
            break
        }
    }

    private func finish(with result: RecordResult, source: InsightsSource, app: AppRef?) {
        let router = OutputRouter(
            history: config.output.keepSessionHistory ? sessionHistory : nil,
            insights: InsightsRecorder(store: insightsStore, config: config)
        )
        do {
            // The app never routes to `json`/`stdout`: there is no stdout to
            // route to, so those fall back to the clipboard.
            let destination: OutputConfig.Destination
            switch config.output.destination {
            case .json, .stdout: destination = .clipboard
            default: destination = config.output.destination
            }
            _ = try router.deliver(
                result: result,
                destination: destination,
                restoreClipboard: config.output.restoresClipboardAfterPaste
                    ? .afterDelay(OutputRouter.ClipboardRestore.pasteSettleDelay)
                    : .never,
                app: app,
                source: source
            )
            lastTranscript = result.transcript
            overlay.send(.delivered(Delivery(
                destination: destination,
                transcriptIsEmpty: result.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                mode: result.mode,
                usedLLM: result.modeKind == .llm,
                modeError: result.modeError,
                modeElapsed: Double(result.timings.modeMs) / 1000
            )))
            if let modeError = result.modeError {
                // Whisper still succeeded and its output was already
                // delivered above (as `result.transcript`, filled in from the
                // raw transcript) — surface the mode failure without
                // pretending the LLM step actually ran.
                status = .failed("\(modeError.message) — copied the raw transcript instead")
                feedback.playError()
            } else {
                status = .idle
                feedback.playDone()
            }
            refreshHistory()
        } catch {
            status = .failed(voxMessage(for: error))
            overlay.send(.failed(VoxError.wrap(error, code: .output, message: voxMessage(for: error))))
            feedback.playError()
        }
        inputLevelDB = -160
        insights.dictationDidFinish()
    }

    private func fail(with error: Error, startedAt: Date, mode: String, app: AppRef? = nil) {
        inputLevelDB = -160
        // No stats row for a failed recording, but the idle analysis timer
        // that the hotkey press cancelled must be rearmed.
        defer { insights.dictationDidFinish() }
        // A hotkey tapped and released before the microphone opened is not a
        // failure worth chiming about, or logging.
        guard (error as? VoxError)?.code != .cancelled else {
            status = .idle
            overlay.send(.cancelled)
            return
        }
        if config.output.keepSessionHistory, config.insightsSettings.keepsSessionHistory(for: app?.bundleID) {
            let voxError = (error as? VoxError) ?? VoxError.wrap(error, code: .internalError, message: voxMessage(for: error))
            try? sessionHistory.append(
                SessionEntry(startedAt: startedAt, mode: mode, model: config.model, error: voxError)
            )
            refreshHistory()
        }
        status = .failed(voxMessage(for: error))
        overlay.send(.failed((error as? VoxError) ?? VoxError.wrap(error, code: .internalError, message: voxMessage(for: error))))
        feedback.playError()
    }

    private func voxMessage(for error: Error) -> String {
        if let error = error as? VoxError { return error.message }
        return error.localizedDescription
    }

    // MARK: - History

    var sessionsFileURL: URL { paths.sessionsFile }

    func refreshHistory() {
        history = (try? sessionHistory.entries()) ?? []
    }

    func clearHistory() {
        try? sessionHistory.clear()
        lastTranscript = nil
        refreshHistory()
    }

    func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
