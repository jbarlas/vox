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
    /// Non-nil when the config file on disk could not be read. At launch
    /// `config` then holds `VoxConfig.unreadableFallback` (no history, stats
    /// or analysis), which is never written back.
    @Published private(set) var configLoadError: String?
    /// Whether `config` is `VoxConfig.unreadableFallback` (the file was
    /// unreadable at launch) rather than settings last read from the file.
    @Published private(set) var usingFallbackConfig = false {
        didSet { insights?.configUnreadable = usingFallbackConfig }
    }

    /// A mode picked in the menu bar for the next dictation only, in the app
    /// it was picked for and within `ModePick.lifetime`. Cleared when a
    /// dictation starts or another app comes to the front; `nil` lets the
    /// app rule or default decide.
    @Published var modePick: ModePick?
    /// The terminal every dictation goes to while it's set ("Send
    /// dictations to"), whichever app is in front. In memory only: it never
    /// survives a quit, and it's cleared once the target is gone. `nil`
    /// delivers to the app in front, as usual.
    @Published var sendTarget: SendTarget? {
        didSet {
            overlay.sendTargetTitle = sendTarget?.title
            if sendTarget?.id != oldValue?.id { sendTargetUnconfirmed = false }
        }
    }
    /// The last listing of terminals Vox can send to, for the menus.
    @Published var sendTargets: [SendTarget] = []
    @Published private(set) var listingSendTargets = false
    /// The pinned target wasn't in the last listing, and Vox couldn't
    /// confirm it's gone (tmux or iTerm2 didn't answer). The pin stays,
    /// and the popover says so; it's dropped only once it's confirmed gone.
    @Published private(set) var sendTargetUnconfirmed = false
    /// Whether Vox may control iTerm2, read without prompting on each
    /// listing. Send to offers "iTerm2 sessions…" while it's `.notAsked`;
    /// the system prompt comes only from that pick.
    @Published private(set) var iTermAccess: ITermAccess = .notRunning
    /// Swapped for a fixed list (and a stubbed send) in offscreen renders.
    var terminalSender = TerminalSender()
    /// Holds a dictation that couldn't be sent, with Copy and Send to….
    let sendFallback = SendFallbackController()

    /// The last app other than Vox that was in front: what a menu-bar
    /// dictation pastes into, and what the Mode menu's "Always use" offers.
    @Published private(set) var lastExternalApp: AppRef?
    private var activationObserver: NSObjectProtocol?

    /// `AXIsProcessTrusted()`, kept here so the warnings clear by themselves:
    /// a view that called it in `body` never redrew when the grant changed.
    @Published private(set) var accessibilityGranted = OutputRouter.hasAccessibilityPermission
    /// Microphone access was refused; only System Settings can undo that.
    @Published private(set) var microphoneDenied = AudioCapture.isDenied
    /// Panes the user was sent to, so the "already listed" hint shows.
    @Published private(set) var grantRequested: Set<PermissionSettingsPane> = []
    private var permissionPoll: Task<Void, Never>?

    /// Called after a config save so the hotkey registration can follow.
    var onConfigChange: ((VoxConfig) -> Void)?

    let paths: VoxPaths
    private let store: ConfigStore
    /// Rebuilt by `apply(_:)` whenever the config changes, so its limit is
    /// always the current one: one built from an old config (the fallback's
    /// 50, or a limit since raised) would trim sessions.json on the next
    /// append.
    private var sessionHistory: SessionHistory
    /// Held across runs so the model stays resident on the GPU between
    /// dictations.
    private let engine = WhisperEngine()
    /// The live preview's own engine (own whisper context and queue), so the
    /// preview model never evicts the main one or delays the final pass.
    /// No token timestamps: the preview only ever uses the text.
    private let previewEngine = WhisperEngine(tokenTimestamps: false)
    private let feedback: FeedbackPlayer
    private let overlay = RecordingOverlayController()
    /// The persistent pill, when "Show the Vox pill" is on; while it is, it
    /// is the HUD. `nil` in offscreen renders (`tracksApps: false`).
    private var pill: PillController?
    /// The live-text bubble, anchored to whichever HUD this dictation uses.
    private lazy var bubble = LiveTextBubbleController { [weak self] in self?.bubbleAnchor() }
    private enum HUDTarget { case pill, overlay, none }
    /// Chosen when a dictation starts; every HUD event of that dictation goes there.
    private var hudTarget: HUDTarget = .none
    /// Opens the Vox window (on a section), for the pill's menu. Set by
    /// `StatusItemController`, which owns the window.
    var openWindow: ((VoxSection?) -> Void)?
    private var pipeline: DictationPipeline?
    private let dictationLifecycle = DictationLifecycle()
    private var activation: HotkeyActivationMachine
    private var tapTimeout: DispatchWorkItem?
    private let insightsStore: InsightsStore
    /// Saves dictation audio off the main thread when `output.keep_recordings`
    /// is on, so pasting never waits on the encoder.
    private let recordingKeeper: RecordingKeeper
    /// Everything the Insights views show. Created once in `init`.
    private(set) var insights: InsightsModel!
    /// Vox window › Meetings.
    private(set) var meetings: MeetingsModel!

    /// `tracksApps: false` (offscreen renders) leaves `lastExternalApp` nil
    /// rather than showing whatever app is in front on this Mac.
    init(paths: VoxPaths = VoxPaths(), tracksApps: Bool = true) {
        let store = ConfigStore(paths: paths)
        var loadError: String?
        var config: VoxConfig
        do {
            config = try store.load()
        } catch {
            // Not the plain defaults: those keep history and stats, which
            // may be exactly what the user turned off.
            config = .unreadableFallback
            loadError =
                (error as? VoxError)?.message ?? error.localizedDescription
        }
        self.paths = paths
        self.store = store
        self.config = config
        self.configLoadError = loadError
        self.usingFallbackConfig = loadError != nil
        self.feedback = FeedbackPlayer(config: config.feedback)
        self.activation = HotkeyActivationMachine(activation: config.hotkey.activation)
        self.sessionHistory = SessionHistory(
            paths: paths,
            limit: config.output.sessionHistoryLimit
        )
        self.insightsStore = InsightsStore(paths: paths)
        self.recordingKeeper = RecordingKeeper(store: RecordingStore(paths: paths), background: true)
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
        insights.configUnreadable = usingFallbackConfig
        meetings = MeetingsModel(
            paths: paths,
            loadConfig: { [weak self] in self?.config ?? VoxConfig() },
            isDictating: { [weak self] in self?.status.isBusy ?? false }
        )
        // `tracksApps: false` is an offscreen render: no background analysis.
        insights.launch(backgroundAnalysis: tracksApps)
        sendFallback.state = self
        sendFallback.hidesFromCapture = !config.feedback.showsTextInScreenCapture
        guard tracksApps else { return }
        pill = PillController(host: self)
        pill?.setEnabled(config.feedback.showsPill)
        bubble.hidesFromCapture = !config.feedback.showsTextInScreenCapture
        lastExternalApp = NSWorkspace.shared.frontmostApplication.flatMap(Self.externalApp)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            // Coming back from System Settings activates some other app.
            MainActor.assumeIsolated { self?.refreshPermissions() }
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let ref = Self.externalApp(app)
            else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastExternalApp = ref
                // A pick was for the app the menu showed; switching away
                // from it ends the pick.
                if let pick = self.modePick, let pickedFor = pick.appBundleId,
                    pickedFor.caseInsensitiveCompare(ref.bundleID ?? "") != .orderedSame
                {
                    self.modePick = nil
                }
            }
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

    // MARK: - Permissions

    /// Re-reads both grants. Cheap; called on app switches, when the
    /// popover or a pane appears, and by the poll after Grant.
    func refreshPermissions() {
        guard !permissionsPinnedForRender else { return }
        let ax = OutputRouter.hasAccessibilityPermission
        if ax != accessibilityGranted { accessibilityGranted = ax }
        let micDenied = AudioCapture.isDenied
        if micDenied != microphoneDenied { microphoneDenied = micDenied }
        if ax { grantRequested.remove(.accessibility) }
        if !micDenied { grantRequested.remove(.microphone) }
    }

    /// Offscreen renders only: show both warnings, hints included, whatever
    /// this Mac has granted the render process (it inherits the terminal's
    /// Accessibility grant, so the warning would otherwise never draw).
    private var permissionsPinnedForRender = false
    /// The popover's full state for a render: a last app, a last
    /// dictation (synthetic) and, optionally, a one-time mode pick.
    func pinPopoverStateForRender(app: AppRef, transcript: String, pickedMode: String?) {
        lastExternalApp = app
        lastTranscript = transcript
        modePick = pickedMode.map { ModePick(mode: $0, appBundleId: app.bundleID) }
    }

    func pinMissingPermissionsForRender() {
        permissionsPinnedForRender = true
        accessibilityGranted = false
        microphoneDenied = true
        grantRequested = Set(PermissionSettingsPane.allCases)
    }

    /// Grant… for Accessibility: the system prompt (only shown when Vox has
    /// no entry yet) plus the Settings pane, then a poll until it takes.
    func requestAccessibility() {
        OutputRouter.promptForAccessibilityPermission()
        refreshPermissions()
        guard !accessibilityGranted else { return }
        grantRequested.insert(.accessibility)
        pollPermissions()
    }

    /// Open Settings… for a refused microphone.
    func requestMicrophone() {
        AudioCapture.openMicrophoneSettings()
        grantRequested.insert(.microphone)
        pollPermissions()
    }

    /// Neither grant posts a change notification, so check every second
    /// for up to two minutes (`PermissionPollPolicy`) while one is pending.
    private func pollPermissions(policy: PermissionPollPolicy = PermissionPollPolicy()) {
        permissionPoll?.cancel()
        permissionPoll = Task { [weak self] in
            let start = Date()
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshPermissions()
                let pending =
                    (self.grantRequested.contains(.accessibility) && !self.accessibilityGranted)
                    || (self.grantRequested.contains(.microphone) && self.microphoneDenied)
                guard policy.shouldPollAgain(elapsed: Date().timeIntervalSince(start), granted: !pending)
                else { return }
                try? await Task.sleep(nanoseconds: UInt64(policy.interval * 1_000_000_000))
            }
        }
    }

    // MARK: - Apps (per-app profiles)

    /// Makes `mode` the rule for `app`, and drops a pending pick (the rule
    /// now gives the same answer).
    func setAppMode(_ mode: String, for app: AppRef) {
        guard let bundleId = app.bundleID else { return }
        if save({ try $0.setAppMode(bundleId: bundleId, appName: app.name, mode: mode) }) == nil {
            modePick = nil
        }
    }

    func removeAppMode(bundleId: String) {
        save { $0.removeAppMode(bundleId: bundleId) }
    }

    /// Apps dictated into in the last `days` days, most first, from the
    /// Insights log (empty when Insights is off or nothing has an app).
    /// `app_modes` entries in config.json that Vox skips and keeps.
    func unreadableAppModeEntries() -> [AppModeRule.Unreadable] {
        store.unreadableAppModeEntries()
    }

    /// Reads the whole log, which can take seconds for a long history, so
    /// it runs off the main thread.
    nonisolated func dictatedApps(days: Double = 30) async -> [AppUsage] {
        let store = insightsStore
        return await Task.detached(priority: .userInitiated) {
            AppUsage.ranked(store.rows(), since: Date().addingTimeInterval(-days * 86_400))
        }.value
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
    ///
    /// Never writes over a config.json it can't read, whether it was
    /// unreadable at launch or became so since (a hand edit): the change is
    /// refused, `configLoadError` says why, and the file stays as it is. A
    /// file repaired since launch is picked up here.
    @discardableResult
    func save(_ mutate: (inout VoxConfig) throws -> Void) -> String? {
        do {
            // Re-read, mutate and write under the cross-process lock, so a
            // `vox config set` racing this cannot be read stale and then
            // overwritten.
            let fresh = try store.updateIfReadable(mutate)
            configLoadError = nil
            usingFallbackConfig = false
            apply(fresh)
            return nil
        } catch let error as UnreadableConfigError {
            configLoadError = error.description
            reportSaveFailure("Can't read config.json; changes aren't saved")
            return error.description
        } catch {
            let message = voxMessage(for: error)
            reportSaveFailure(message)
            return message
        }
    }

    /// A refused save shows in the menu bar, but never over a dictation in
    /// progress: that would make the popover offer Start while recording,
    /// and Stop (which checks for `.recording`) couldn't end it. The caller
    /// still gets the message to show where the edit was made.
    private func reportSaveFailure(_ message: String) {
        guard !status.isBusy else { return }
        status = .failed(message)
    }

    /// The explicit way out of an unreadable config: move it aside (kept as
    /// a timestamped `config.invalid-*.json`) and start from defaults.
    /// Returns where the old file went, or an error message.
    func resetUnreadableConfig() -> Result<URL?, Error> {
        do {
            let backup: URL? = try store.withLock {
                // Repaired meanwhile: nothing to reset.
                if (try? store.load()) != nil { return nil }
                let moved = try store.quarantineUnreadableFile()
                try store.save(VoxConfig())
                return moved
            }
            reloadConfig()
            return .success(backup)
        } catch {
            return .failure(error)
        }
    }

    func reloadConfig() {
        do {
            let loaded = try store.load()
            configLoadError = nil
            usingFallbackConfig = false
            apply(loaded)
        } catch {
            configLoadError = voxMessage(for: error)
        }
    }

    /// While running on the fallback, try the file again: the user may have
    /// fixed it in an editor without ever opening the Vox window. Called when
    /// a dictation starts and when the popover opens.
    func retryConfigIfOnFallback() {
        guard usingFallbackConfig, !status.isBusy else { return }
        reloadConfig()
        if !usingFallbackConfig, case .failed = status { status = .idle }
    }

    /// Everything that follows the config, in one place, for a save, a
    /// reload and a reset alike (reload used to skip the hotkey and the
    /// session history limit).
    private func apply(_ newConfig: VoxConfig) {
        config = newConfig
        feedback.config = newConfig.feedback
        activation.activation = newConfig.hotkey.activation
        if newConfig.output.sessionHistoryLimit != sessionHistory.limit {
            sessionHistory = SessionHistory(paths: paths, limit: newConfig.output.sessionHistoryLimit)
        }
        onConfigChange?(newConfig)
        insights?.configDidChange(newConfig)
        pill?.setEnabled(newConfig.feedback.showsPill)
        bubble.hidesFromCapture = !newConfig.feedback.showsTextInScreenCapture
        sendFallback.hidesFromCapture = !newConfig.feedback.showsTextInScreenCapture
        if !newConfig.livePreviewSettings.isEnabled { previewEngine.unloadModelWhenIdle() }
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
    /// the defaults: source `popover`, no frontmost app. `startDictation`
    /// then targets the last app before Vox, for its mode and its privacy
    /// rules alike.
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
                hud(.recordingLocked)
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
        meetings.prepareToQuit()
        return dictationLifecycle.requestTermination(whenReady: whenReady)
    }

    @discardableResult
    func startDictation(modeName: String? = nil, source: InsightsSource = .popover, app: AppRef? = nil) -> Bool {
        guard dictationLifecycle.canStart else { return false }
        retryConfigIfOnFallback()
        let startedAt = Date()
        // The app the text goes to, resolved once: its mode and its history,
        // recording and stats rules all follow this same app (see
        // `DictationTarget`).
        // While a terminal is pinned, the text goes there, so that app's mode
        // and privacy rules apply, not those of the app in front. A pin whose
        // app Vox couldn't tell (a detached tmux session) gets no app at all:
        // the default mode, and no app's rules.
        let pinned = sendTarget
        let target = pinned.map { $0.app } ?? DictationTarget.resolve(source: source, frontmost: app, lastExternal: lastExternalApp)
        // A menu-bar pick counts for this one dictation, if it is still for
        // this app and recent enough.
        let picked = modeName ?? modePick?.mode(forApp: target?.bundleID, at: startedAt)
        let resolution = ModeResolution.resolve(config: config, picked: picked, appBundleId: target?.bundleID)
        modePick = nil
        let requestedMode = resolution.mode
        hudTarget = pill?.isEnabled == true ? .pill : (config.feedback.showOverlay ? .overlay : .none)
        let preview = makePreviewRunner()
        let pipeline = DictationPipeline(config: config, paths: paths, engine: engine, preview: preview)
        self.pipeline = pipeline
        status = .recording
        inputLevelDB = -160
        feedback.playStart()
        switch hudTarget {
        case .pill: pill?.begin()
        case .overlay: overlay.begin()
        case .none: break
        }
        bubble.send(.began(previewOn: preview != nil, showsDelivered: hudTarget == .pill))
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
                self.finish(with: result, source: source, app: target, audio: pipeline.capturedAudio, pinnedAtStart: pinned)
            } catch {
                self.fail(with: error, startedAt: startedAt, mode: requestedMode, app: target)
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

    /// Sends a HUD event to the HUD this dictation uses.
    private func hud(_ event: HUDEvent) {
        switch hudTarget {
        case .pill: pill?.send(event)
        case .overlay: overlay.send(event)
        case .none: break
        }
    }

    private func bubbleAnchor() -> LiveTextBubbleController.Anchor? {
        switch hudTarget {
        case .pill: return pill?.anchor()
        case .overlay: return overlay.capsuleAnchor()
        case .none: return nil
        }
    }

    /// The live preview for this dictation, or nil: off in settings, no HUD
    /// to anchor its bubble to, no English preview model (or it isn't
    /// downloaded: the preview never downloads anything), or the Mac is hot
    /// or in Low Power Mode. Any of these means no preview and nothing else.
    private func makePreviewRunner() -> LivePreviewRunner? {
        let settings = config.livePreviewSettings
        guard settings.isEnabled, hudTarget != .none else { return nil }
        let info = ProcessInfo.processInfo
        guard info.thermalState != .serious, info.thermalState != .critical, !info.isLowPowerModeEnabled,
            let model = settings.resolvedModel(language: config.language, physicalMemory: info.physicalMemory)
        else { return nil }
        let modelPath = paths.modelFile(for: model)
        guard FileManager.default.fileExists(atPath: modelPath.path) else { return nil }
        let vocabulary = VocabularyEntry.merge(user: config.vocabulary, corpus: CorpusVocabularyStore(paths: paths).loadForInference())
        return LivePreviewRunner(
            model: model,
            modelPath: modelPath,
            language: config.language,
            initialPrompt: VocabInjector.initialPrompt(entries: vocabulary),
            interval: settings.interval,
            speechThresholdDB: config.recording.silenceThresholdDB,
            engine: previewEngine,
            onSnapshot: { snapshot in
                Task { @MainActor [weak self] in self?.bubble.send(.preview(snapshot)) }
            }
        )
    }

    private func apply(level: Double) {
        inputLevelDB = level
        switch hudTarget {
        case .pill: pill?.update(levelDB: level)
        case .overlay: overlay.update(levelDB: level)
        case .none: break
        }
    }

    private func apply(stage: DictationPipeline.Stage) {
        switch stage {
        case .recording:
            status = .recording
            hud(.recordingStarted(at: Date()))
            if activation.isLocked { hud(.recordingLocked) }
        case .transcribing, .processingMode:
            recordingDidEnd()
            status = .processing
            hud(.transcriptionStarted)
            bubble.send(.recordingStopped)
        case .transcribed(let text):
            bubble.send(.transcribed(text))
        case .awaitingLLM(let mode, let model):
            hud(.llmRequestStarted(mode: mode, model: model, at: Date()))
            bubble.send(.smoothingStarted)
        case .finished:
            break
        }
    }

    /// The stop chime belongs here, not in `stopDictation()`: a recording
    /// also ends on silence or the duration cap. A recording too short to
    /// transcribe never reaches `.transcribing`, so `finish` calls it too.
    private func recordingDidEnd() {
        guard status != .processing else { return }
        feedback.playStop()
        tapTimeout?.cancel()
        activation.recordingEnded()
    }

    private func finish(with result: RecordResult, source: InsightsSource, app: AppRef?, audio: PCMAudio?, pinnedAtStart: SendTarget? = nil) {
        recordingDidEnd()
        // The keeper decides whether to keep the audio from `config.json` as
        // it is on disk, on its own queue: `vox config set
        // output.keep_recordings off` applies at once even while this app
        // runs, and main never reads or decodes the file for it.
        let router = OutputRouter(
            history: config.output.keepSessionHistory ? sessionHistory : nil,
            insights: InsightsRecorder(store: insightsStore, config: config),
            recordings: recordingKeeper
        )
        defer { finishedDelivery(audio: audio) }
        switch SendPinPolicy.route(pinnedAtStart: pinnedAtStart, pinnedNow: sendTarget) {
        case .normal:
            break
        case .target(let target):
            finishPinned(result, router: router, app: app, source: source, audio: audio, target: target)
            return
        case .holdForUser:
            finishPinned(result, router: router, app: app, source: source, audio: audio, target: nil)
            return
        }
        do {
            // The app never routes to `json`/`stdout`: there is no stdout to
            // route to, so those fall back to the clipboard.
            let fallback: OutputConfig.Destination
            switch config.output.destination {
            case .json, .stdout: fallback = .clipboard
            default: fallback = config.output.destination
            }
            // The same app that chose the mode and the privacy rules
            // (`DictationTarget`) chooses paste, copy or neither.
            let output = config.resolvedOutput(for: app?.bundleID, default: fallback)
            let destination = output.destination
            _ = try router.deliver(
                result: result,
                destination: destination,
                restoreClipboard: output.restoreClipboard
                    ? .afterDelay(OutputRouter.ClipboardRestore.pasteSettleDelay)
                    : .never,
                app: app,
                source: source,
                audio: audio
            )
            // A misclick or silence delivered nothing: keep the previous
            // dictation as "last", with its Copy again.
            if DictationGate.delivers(result.transcript) { lastTranscript = result.transcript }
            bubble.send(.delivered(text: result.transcript))
            hud(.delivered(Delivery(
                destination: destination,
                transcriptIsEmpty: result.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                mode: result.mode,
                // An LLM mode that skipped its request (too few words, no
                // speech) didn't refine anything.
                usedLLM: result.modeKind == .llm && result.llmModel != nil,
                modeError: result.modeError,
                fallback: result.fallback,
                modeElapsed: Double(result.timings.modeMs) / 1000,
                skipReason: result.skipReason,
                appRule: output.changedBy,
                keptNowhere: destination == .none && !(config.output.keepSessionHistory
                    && config.insightsSettings.keepsSessionHistory(for: app?.bundleID))
            )))
            if let modeError = result.modeError {
                // Whisper still succeeded and its output was already
                // delivered above (as `result.transcript`: the local cleanup,
                // or the raw transcript) — surface the mode failure without
                // pretending the LLM step actually ran.
                let delivered = result.fallback == .cleanup
                    ? "cleaned up without AI instead" : "delivered the raw transcript instead"
                status = .failed("\(modeError.message) — \(delivered)")
                feedback.playError()
            } else if result.skipReason == .tooShort {
                // A misclick: the HUD's "Too short" is the whole indication.
                status = .idle
            } else {
                status = .idle
                feedback.playDone()
            }
            refreshHistory()
        } catch {
            status = .failed(voxMessage(for: error))
            bubble.send(.ended)
            hud(.failed(VoxError.wrap(error, code: .output, message: voxMessage(for: error))))
            feedback.playError()
        }
    }

    /// What every finished dictation does last, however it was delivered.
    private func finishedDelivery(audio: PCMAudio?) {
        inputLevelDB = -160
        if audio != nil {
            // Once the background encode has landed (or was skipped), so the
            // new row shows its play button. Nothing blocks waiting for it.
            recordingKeeper.whenIdle { [weak self] in
                Task { @MainActor in self?.insights.recordingsDidChange() }
            }
        }
        insights.dictationDidFinish()
    }

    /// A dictation that began with a terminal pinned. It's logged as usual
    /// (history, stats, recording), then written into `target` off the main
    /// thread. It never goes to the clipboard or the app in front: if the
    /// send can't happen (`target == nil` means the pin changed meanwhile),
    /// the text is held with Copy and Send to….
    private func finishPinned(
        _ result: RecordResult, router: OutputRouter, app: AppRef?, source: InsightsSource, audio: PCMAudio?, target: SendTarget?
    ) {
        _ = try? router.deliver(result: result, destination: .none, app: app, source: source, audio: audio)
        if DictationGate.delivers(result.transcript) { lastTranscript = result.transcript }
        refreshHistory()
        let text = result.transcript
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        func delivery(sentTo: String? = nil, notSent: String? = nil) -> Delivery {
            Delivery(
                destination: .none, transcriptIsEmpty: isEmpty, mode: result.mode,
                usedLLM: result.modeKind == .llm && result.llmModel != nil,
                modeError: result.modeError, fallback: result.fallback, modeElapsed: Double(result.timings.modeMs) / 1000,
                sentTo: sentTo, notSent: notSent, skipReason: result.skipReason
            )
        }
        // The live bubble ends here: the text goes to the terminal, or to
        // the held panel if it can't.
        bubble.send(.ended)
        guard !isEmpty else {
            hud(.delivered(delivery()))
            status = .idle
            return
        }
        guard let target else {
            holdUnsent(text, reason: "The send target changed while Vox was transcribing, so nothing was sent.")
            hud(.delivered(delivery(notSent: "Kept for you to copy or send")))
            status = .idle
            feedback.playError()
            return
        }
        let sender = terminalSender
        // What the terminal got instead of the mode's output, for the status.
        let modeError = result.modeError.map { error in
            "\(error.message) — " + (result.fallback == .cleanup ? "cleaned up without AI and sent" : "sent the raw transcript instead")
        }
        Task { @MainActor in
            let outcome = await Task.detached(priority: .userInitiated) { sender.send(text, to: target) }.value
            self.applySendOutcome(outcome, text: text, target: target, modeError: modeError, delivery: delivery)
        }
    }

    private func applySendOutcome(
        _ outcome: SendOutcome, text: String, target: SendTarget, modeError: String?, delivery: (String?, String?) -> Delivery
    ) {
        switch outcome {
        case .sent:
            hud(.delivered(delivery(target.title, nil)))
            if let modeError {
                status = .failed(modeError)
                feedback.playError()
            } else {
                status = .idle
                feedback.playDone()
            }
        case .nothingToSend:
            hud(.delivered(delivery(nil, nil)))
            status = .idle
        case .targetGone, .failed:
            let reason = Self.notSentReason(outcome, target: target)
            if SendPinPolicy.clearsPin(after: outcome), sendTarget?.id == target.id { sendTarget = nil }
            holdUnsent(text, reason: reason)
            hud(.delivered(delivery(nil, reason)))
            status = .idle
            feedback.playError()
        }
    }

    static func notSentReason(_ outcome: SendOutcome, target: SendTarget) -> String {
        switch outcome {
        case .targetGone: return "\(target.title) has closed, so nothing was sent. Unpinned."
        case .failed(let message): return message
        case .sent, .nothingToSend: return ""
        }
    }

    /// Shows a dictation that wasn't delivered, with Copy and Send to….
    func holdUnsent(_ text: String, reason: String) {
        sendFallback.show(text: text, reason: reason)
    }

    /// Sends held text (the fallback's Send to…). Doesn't pin.
    func sendHeld(_ text: String, to target: SendTarget) async -> SendOutcome {
        let sender = terminalSender
        let outcome = await Task.detached(priority: .userInitiated) { sender.send(text, to: target) }.value
        // A dictation in progress owns the HUD; the panel closing is
        // confirmation enough then.
        if outcome == .sent, !status.isBusy {
            hudTarget = pill?.isEnabled == true ? .pill : (config.feedback.showOverlay ? .overlay : .none)
            switch hudTarget {
            case .pill: pill?.begin()
            case .overlay: overlay.begin()
            case .none: break
            }
            hud(.delivered(Delivery(destination: .none, transcriptIsEmpty: false, mode: "", usedLLM: false, sentTo: target.title)))
        }
        return outcome
    }

    /// Lists the terminals Vox can send to (off the main thread). A pin
    /// that isn't listed is checked on its own, and dropped only if that
    /// check says it's gone: a listing that timed out or was refused
    /// (iTerm2 busy, Automation not allowed) keeps the pin.
    /// The user picked "iTerm2 sessions…": ask macOS (its prompt shows
    /// now, if they haven't answered before), then list again.
    func requestITermAccess() async {
        let sender = terminalSender
        iTermAccess = await Task.detached(priority: .userInitiated) { sender.iTermAccess(ask: true) }.value
        await refreshSendTargets()
    }

    /// Offscreen renders only: the popover's "couldn't check" state.
    func markSendTargetUnconfirmedForRender() { sendTargetUnconfirmed = true }

    func refreshSendTargets() async {
        guard !listingSendTargets else { return }
        listingSendTargets = true
        defer { listingSendTargets = false }
        let sender = terminalSender
        let pinned = sendTarget
        let (targets, presence, access) = await Task.detached(priority: .userInitiated) { () -> ([SendTarget], TargetPresence?, ITermAccess) in
            let access = sender.iTermAccess(ask: false)
            let targets = sender.listTargets()
            guard let pinned, !targets.contains(where: { $0.id == pinned.id }) else { return (targets, nil, access) }
            return (targets, sender.presence(of: pinned), access)
        }.value
        sendTargets = targets
        iTermAccess = access
        // The pin may have changed while listing; only judge the one checked.
        guard let pinned, sendTarget?.id == pinned.id else { return }
        if let presence, SendPinPolicy.clearsPin(presence: presence) {
            sendTarget = nil
        } else {
            sendTargetUnconfirmed = presence == .unknown
        }
    }

    private func fail(with error: Error, startedAt: Date, mode: String, app: AppRef? = nil) {
        inputLevelDB = -160
        bubble.send(.ended)
        // No stats row for a failed recording, but the idle analysis timer
        // that the hotkey press cancelled must be rearmed.
        defer { insights.dictationDidFinish() }
        // A hotkey tapped and released before the microphone opened is not a
        // failure worth chiming about, or logging.
        guard (error as? VoxError)?.code != .cancelled else {
            status = .idle
            hud(.cancelled)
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
        hud(.failed((error as? VoxError) ?? VoxError.wrap(error, code: .internalError, message: voxMessage(for: error))))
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

    /// Clearing history deletes the kept recordings with it.
    func clearHistory() {
        try? sessionHistory.clear()
        lastTranscript = nil
        refreshHistory()
        insights.refresh()
    }

    func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Pill

extension AppState: PillHost {
    /// Vox never activates for a pill click, so the app in front is the
    /// one the user was in: it is the target, as for the hotkey.
    func pillStartOrStop() {
        toggleDictation(source: .pill, app: Self.frontmostApp())
    }

    /// The same setting as in Settings, so the menu bar can bring it back.
    func pillHide() {
        save { $0.feedback.showPill = false }
    }

    func pillOpenVox() { openWindow?(nil) }
    func pillOpenSettings() { openWindow?(.general) }

    /// Shows or hides the pill (the popover's row and Settings).
    func setPillShown(_ shown: Bool) {
        save { $0.feedback.showPill = shown }
    }
}
