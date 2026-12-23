import AVFoundation
import AppKit
import Combine
import Foundation
import VoxCore
import VoxKit

/// The data object behind every Insights view (Settings pane, Privacy & data,
/// popover Today card). The views only ever see this, never `AppState`, so
/// they can move into a standalone window later unchanged.
///
/// Owns the background analysis task. Nothing here can affect a dictation:
/// every file and LLM error ends up in `statusMessage`, and
/// `dictationWillStart()` cancels any in-flight analysis so Ollama and
/// whisper.cpp never compete for the GPU. Background passes drain through
/// `InsightsAnalysisQueue` (VoxKit), which waits for a quiet moment: no
/// dictation for 2 min, no memory pressure, and a model that won't make
/// Ollama evict the dictation model.
@MainActor
final class InsightsModel: ObservableObject {
    enum AnalysisActivity: Equatable {
        case idle
        case running(done: Int, total: Int)
    }

    @Published var range: InsightsRange = .week {
        didSet { if oldValue != range { recompute() } }
    }
    @Published var searchQuery = ""
    /// The category opened in Top categories to show its topics.
    @Published var expandedCategory: String?
    /// Recent sessions narrowed to one category (from Top categories).
    @Published var categoryFilter: String? {
        didSet { if oldValue != categoryFilter { recompute() } }
    }
    /// History narrowed to one app, by bundle ID.
    @Published var appFilter: String? {
        didSet { if oldValue != appFilter { recompute() } }
    }
    /// The Recent sessions row shown expanded.
    @Published var expandedSession: UUID?
    /// Offscreen renders only: draw this row as hovered, and open the
    /// expanded row on this tab.
    @Published var previewHover: UUID?
    var previewTab: InsightsSessionText.Tab?
    /// Offscreen renders only: draw this row's keyboard-focus ring.
    @Published var previewFocus: UUID?
    @Published private(set) var report: InsightsReport
    @Published private(set) var todayReport: InsightsReport
    @Published private(set) var recent: [InsightsSessionItem] = []
    /// How many sessions match History's range, search and filters; `recent`
    /// holds at most `recentLimit` of them.
    @Published private(set) var listedCount = 0
    static let recentLimit = 200
    /// The WPM chart for the selected range.
    @Published private(set) var chart = InsightsChartSeries.empty
    /// Sessions in the range with no app: recorded before app tracking
    /// existed (backfilled), or started from the popover or CLI.
    @Published private(set) var appless = InsightsAppCoverage()
    @Published private(set) var settings: InsightsConfig
    @Published private(set) var analysisLLM: LLMConfig
    @Published private(set) var activity: AnalysisActivity = .idle
    /// The background queue's state: shown as "Waiting for a quiet moment".
    @Published private(set) var queueState: InsightsAnalysisQueue.State = .idle
    @Published private(set) var statusMessage: String?
    /// Apps seen in the stats, for the "Add app" menu in Privacy & data.
    @Published private(set) var knownApps: [AppRef] = []

    // Keep recordings (`output.keep_recordings`).
    /// `output.keep_recordings` as on disk; `nil` when the key is missing.
    @Published private(set) var keepRecordingsSetting: RecordingRetention?
    /// config.json can't be read, so the settings in hand are the locked-down
    /// fallback, not the file's (`AppState.usingFallbackConfig`).
    @Published var configUnreadable = false
    /// What the picker shows (`.notSet` for a missing key with recordings).
    var keepRecordings: RecordingRetention {
        if configUnreadable { return .off }
        return RecordingRetention.display(setting: keepRecordingsSetting, hasRecordings: recordingUsage.count > 0)
    }
    /// `output.keep_session_history` and `output.session_history_limit`:
    /// a recording only lives as long as its history entry.
    @Published private(set) var keepsHistory = true
    @Published private(set) var historyLimit: Int?
    @Published private(set) var recordingUsage = RecordingStore.Usage()
    /// Sessions with a kept recording.
    @Published private(set) var recordedSessions: Set<UUID> = []
    /// Flagged dictations by session id (FR-6.1), with G when given.
    @Published private(set) var issues: [UUID: FlaggedIssue] = [:]
    /// The flagged clips on disk (Privacy & data).
    @Published private(set) var flaggedClipUsage = IssueStore.Usage()
    /// The session whose flag sheet is open.
    @Published var flagging: InsightsSessionItem?
    /// Saved ideal outputs (`GoldStore`), by session.
    @Published private(set) var ideals: [UUID: GoldCase] = [:]
    /// `gold.json` exists but this Vox can't use it (Privacy & data offers
    /// to delete it).
    @Published private(set) var idealsFileUnusable = false
    /// The evaluation engine's outputs and your blind picks (Privacy & data).
    @Published private(set) var evalOutputCount = 0
    @Published private(set) var evalPickCount = 0
    /// Why the last ideal couldn't be saved, shown on the row.
    @Published var idealError: String?
    /// `sessions.corrupt-*.json`: history files that couldn't be read and
    /// were set aside when a new history was started. They still hold
    /// transcripts, so Privacy & data lists them with a Delete button.
    @Published private(set) var historyBackups: [URL] = []
    /// Erases of private data that stopped retrying (`PrivateDataEraser`):
    /// Privacy & data says what's left and offers Try again.
    @Published private(set) var eraseFailures: [PrivateDataEraser.PersistentFailure] = []
    /// Backups the History notice was dismissed for (by file name), so it
    /// shows once per set-aside file.
    @Published private var dismissedBackupNotices: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: InsightsModel.dismissedBackupNoticesKey) ?? [])
    static let dismissedBackupNoticesKey = "dismissedHistoryBackupNotices"

    /// Show History's one-time notice: a backup nobody dismissed yet.
    var showsHistoryBackupNotice: Bool {
        historyBackups.contains { !dismissedBackupNotices.contains($0.lastPathComponent) }
    }
    /// Installed models, for "Re-transcribe with…".
    @Published private(set) var installedModels: [String] = []
    /// Re-transcriptions shown next to a session's text, until dismissed.
    /// Never written to history unless the user replaces the original.
    @Published var retranscriptions: [UUID: Retranscription] = [:]
    @Published private(set) var playing: UUID?
    /// Offscreen renders only: the models "Re-transcribe with…" lists.
    var previewModels: [String]?
    /// Offscreen renders only: the row that opens with Edit as Ideal… shown.
    var previewIdealEdit: UUID?

    private let store: InsightsStore
    private let paths: VoxPaths
    private let loadConfig: () -> VoxConfig
    private let saveConfig: ((inout VoxConfig) throws -> Void) -> String?
    private let isDictating: () -> Bool

    private var rows: [InsightsRow] = []
    private var analyses: [UUID: AnalysisRecord] = [:]
    /// Session history's text per session, for Recent sessions (read on
    /// refresh, off the main actor; never leaves this Mac).
    private var history: InsightsSessionText.Index?
    private let recordingStore: RecordingStore
    /// Re-transcribes a kept recording: (audio, model, config) → text, off
    /// the main actor. Replaceable so offscreen renders never load a model.
    var retranscriber: @Sendable (URL, String, VoxConfig, Retranscriber.PromptChoice, WhisperEngine.CancelToken) async throws -> Retranscriber.Output
    /// The running re-transcription's own token: cancelling it stops that
    /// run only, even before it has reached whisper.cpp.
    private var retranscribeToken: WhisperEngine.CancelToken?

    /// Stops the re-transcription in flight (a dictation is starting, or
    /// its result was dismissed).
    func cancelRetranscription() {
        retranscribeToken?.cancel()
        retranscribeToken = nil
    }
    /// One re-transcription at a time, app-wide: each loads its own model.
    var isRetranscribing: Bool { retranscriptions.values.contains { $0.state == .running } }
    private var player: AVAudioPlayer?
    private var playerDelegate: PlayerDelegate?
    private var sweepTimer: Task<Void, Never>?
    /// Recordings are swept on launch and then this often.
    static let recordingSweepInterval: TimeInterval = 24 * 3600
    private var analysisTask: Task<AnalysisBatchOutcome, Never>?
    private lazy var queue: InsightsAnalysisQueue = {
        let queue = InsightsAnalysisQueue(
            work: self,
            policy: Self.queuePolicy(for: settings),
            conditions: MacSystemConditions(),
            probe: OllamaPSProbe(),
            scheduler: SystemBackgroundActivity()
        )
        queue.onStateChange = { [weak self] state in self?.queueState = state }
        return queue
    }()
    private var memoryMonitor: MemoryPressureMonitor?
    /// The evaluation engine's deep-idle runs (`EvalGate`). It hears about
    /// dictations here, like the analysis queue, and never shares Ollama
    /// with an analysis pass.
    private(set) lazy var evaluation: EvaluationScheduler = {
        let scheduler = EvaluationScheduler(paths: paths, loadConfig: loadConfig, isDictating: isDictating)
        scheduler.isAnalysisRunning = { [weak self] in self?.queueState == .running }
        scheduler.onResults = { [weak self] in
            self?.evaluationModel.reload()
            self?.recordingsDidChange()  // Privacy & data's counts
        }
        return scheduler
    }()
    /// What the Evaluation pane shows.
    private(set) lazy var evaluationModel = EvaluationModel(paths: paths, loadConfig: loadConfig)
    /// False until `launch(backgroundAnalysis: true)`: renders and the
    /// moments before launch never schedule analysis.
    private var backgroundAnalysisAllowed = false
    private var lastCompaction: Date?
    /// Bumped per recompute, so a slow background pass that finishes after a
    /// newer one cannot overwrite its results.
    private var computeGeneration = 0
    private var searchDebounce: Task<Void, Never>?
    /// Compaction (retention) runs at most this often while the app stays up.
    static let compactionInterval: TimeInterval = 24 * 3600

    static let batchSize = 10

    init(
        paths: VoxPaths,
        loadConfig: @escaping () -> VoxConfig,
        saveConfig: @escaping ((inout VoxConfig) throws -> Void) -> String?,
        isDictating: @escaping () -> Bool
    ) {
        self.paths = paths
        self.store = InsightsStore(paths: paths)
        self.loadConfig = loadConfig
        self.saveConfig = saveConfig
        self.isDictating = isDictating
        self.recordingStore = RecordingStore(paths: paths)
        // Its own engine, unloaded after each run (on the engine's queue,
        // never on main): a model picked here must not stay resident next to
        // the dictation model.
        let retranscriber = Retranscriber(paths: paths, engine: WhisperEngine())
        self.retranscriber = { url, model, config, prompt, token in
            try await retranscriber.transcribe(
                audioAt: url, model: model, config: config, prompt: prompt, unloadAfter: true, cancel: token
            )
        }
        let config = loadConfig()
        self.keepRecordingsSetting = config.output.keepRecordings
        self.keepsHistory = config.output.keepSessionHistory
        self.historyLimit = config.output.sessionHistoryLimit
        self.settings = config.insightsSettings
        self.analysisLLM = config.insightsAnalysisLLM
        let empty = InsightsAggregator.report(rows: [], analyses: [:], range: .week)
        self.report = empty
        self.todayReport = empty
    }

    // MARK: Lifecycle hooks (called by AppState)

    /// On launch: one-time backfill from session history, retention
    /// compaction, then the first load. `backgroundAnalysis: false`
    /// (offscreen renders) never starts the analysis queue, so a render
    /// never talks to an LLM endpoint.
    func launch(backgroundAnalysis: Bool = true) {
        let store = store
        let paths = paths
        let config = loadConfig()
        Task.detached(priority: .utility) {
            // With stats off, no file is created and no marker written, so a
            // later opt-in still backfills.
            if config.insightsSettings.isEnabled {
                let history = SessionHistory(paths: paths, limit: nil)
                _ = try? store.backfillIfNeeded(
                    from: { (try? history.entries()) ?? [] },
                    silenceTimeoutSeconds: config.recording.silenceTimeoutSeconds
                )
            }
            try? store.compact(retentionDays: config.insightsSettings.retentionDays)
            await MainActor.run {
                self.lastCompaction = Date()
                self.refresh()
                self.backgroundAnalysisAllowed = backgroundAnalysis
                // Renders never schedule an evaluation either.
                if backgroundAnalysis { self.evaluation.update() }
                // A minute to settle after launch, like the old idle timer.
                self.updateQueueSchedule(firstCheckAfter: 60)
            }
        }
        scheduleRecordingSweeps()
        if backgroundAnalysis {
            memoryMonitor = MemoryPressureMonitor { [weak self] level in self?.queue.memoryPressureChanged(level) }
        }
    }

    /// Recordings expire on launch and then daily, whether or not anything
    /// is dictated (the app can stay up for weeks).
    private func scheduleRecordingSweeps() {
        sweepTimer?.cancel()
        sweepTimer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sweepRecordings()
                try? await Task.sleep(nanoseconds: UInt64(Self.recordingSweepInterval * 1_000_000_000))
            }
        }
    }

    /// Enforces `output.keep_recordings` as it is on disk now (the CLI may
    /// have changed it), off the main actor. A `config.json` that can't be
    /// read deletes nothing: never the app's cached (or default) config.
    func sweepRecordings() async {
        let store = recordingStore
        let paths = paths
        let swept = await Task.detached(priority: .utility) {
            // Words sidecars an older binary's history trim left behind.
            SessionHistory(paths: paths, limit: nil).sweepOrphanWords()
            return store.sweepPerConfig().map { $0.config.output.keepRecordings }
        }.value
        if let setting = swept { keepRecordingsSetting = setting }
        recordingsDidChange()
    }

    /// A hotkey press or popover start: stop any analysis immediately.
    func dictationWillStart() {
        evaluation.dictationWillStart()
        queue.dictationWillStart()
        analysisTask?.cancel()
        // The dictation gets the GPU to itself: a re-transcription stops at
        // whisper.cpp's next step and says why.
        if isRetranscribing { cancelRetranscription() }
    }

    func dictationDidFinish() {
        compactIfDue()
        refresh()
        queue.dictationDidFinish()
        evaluation.dictationDidFinish()
    }

    /// Enforces retention while the app stays running (it can run for weeks).
    private func compactIfDue() {
        guard let days = settings.retentionDays else { return }
        if let lastCompaction, Date().timeIntervalSince(lastCompaction) < Self.compactionInterval { return }
        lastCompaction = Date()
        let store = store
        Task.detached(priority: .utility) {
            try? store.compact(retentionDays: days)
            await MainActor.run { self.refresh() }
        }
    }

    func configDidChange(_ config: VoxConfig) {
        let retentionChanged = settings.retentionDays != config.insightsSettings.retentionDays
        let analysisWasOn = settings.analysisEnabled
        settings = config.insightsSettings
        if retentionChanged, let days = settings.retentionDays {
            let store = store
            Task.detached(priority: .utility) {
                try? store.compact(retentionDays: days)
                await MainActor.run { self.refresh() }
            }
        }
        analysisLLM = config.insightsAnalysisLLM
        keepsHistory = config.output.keepSessionHistory
        historyLimit = config.output.sessionHistoryLimit
        let retentionWas = keepRecordingsSetting
        keepRecordingsSetting = config.output.keepRecordings
        // A shorter period (or off) applies at once.
        if keepRecordingsSetting != retentionWas { Task { await sweepRecordings() } }
        // Switched off: a manual pass in flight stops too.
        if analysisWasOn, !settings.analysisEnabled { analysisTask?.cancel() }
        updateQueueSchedule()
        recompute()
        // A schedule change (from Settings or a CLI edit picked up by a
        // save) applies now, not at the next launch.
        if backgroundAnalysisAllowed { evaluation.update() }
    }

    // MARK: Data

    func refresh() {
        Task { await reload() }
        recordingsDidChange()
    }

    /// Reads the files off the main actor and returns once the in-memory
    /// rows are current (the queue checks what's pending right after).
    private func reload() async {
        let store = store
        let paths = paths
        let (rows, analyses, history) = await Task.detached(priority: .userInitiated) {
            (store.rows(), store.analyses(), InsightsSessionText.Index((try? SessionHistory(paths: paths, limit: nil).entries()) ?? []))
        }.value
        self.rows = rows
        self.analyses = analyses
        self.history = history
        recompute()
    }

    /// Privacy & data's Try again: restarts given-up erases now.
    func retryErase() {
        let paths = paths
        Task.detached(priority: .userInitiated) {
            _ = try? PrivateDataEraser(paths: paths).retryAbandoned()
            await MainActor.run { self.recordingsDidChange() }
        }
    }

    /// Re-reads which sessions have a recording and the installed models.
    func recordingsDidChange() {
        let store = recordingStore
        let paths = paths
        Task.detached(priority: .userInitiated) {
            let recordings = store.recordings()
            let models = Retranscriber.installedModels(paths: paths)
            let backups = SessionHistory(paths: paths, limit: nil).corruptBackups()
            let eraseFailures = PrivateDataEraser(paths: paths).persistentFailures()
            let issues = FlaggedIssue.load(paths: paths)
            let clipUsage = IssueStore(paths: paths).audioUsage()
            let goldStore = GoldStore(paths: paths)
            let gold = goldStore.cases()
            let goldUnusable = goldStore.hasUnusableFile
            let evalOutputs = EvalResultsStore(paths: paths).allOutputs().count
            let evalPicks = PickStore(paths: paths).picks().count
            await MainActor.run {
                if self.previewIssues == nil { self.issues = issues }
                self.flaggedClipUsage = clipUsage
                self.ideals = Dictionary(gold.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                self.idealsFileUnusable = goldUnusable
                self.evalOutputCount = evalOutputs
                self.evalPickCount = evalPicks
                self.historyBackups = backups
                self.eraseFailures = eraseFailures
                self.recordedSessions = Set(recordings.map(\.id))
                self.recordingUsage = RecordingStore.Usage(
                    count: recordings.count, bytes: recordings.reduce(0) { $0 + $1.bytes }
                )
                self.installedModels = self.previewModels ?? models
            }
        }
    }

    /// Builds the reports off the main actor (they scan every row) and
    /// publishes them. Cheap to call often: stale results are dropped.
    private func recompute() {
        computeGeneration += 1
        let generation = computeGeneration
        let rows = rows
        let analyses = analyses
        let range = range
        let settings = settings
        let query = searchQuery
        let category = categoryFilter
        let app = appFilter
        let history = history
        let keepsHistory = keepsHistory
        Task.detached(priority: .userInitiated) {
            let computed = Self.compute(
                rows: rows, analyses: analyses, range: range, settings: settings, query: query, category: category,
                app: app, history: history, keepsHistory: keepsHistory
            )
            await MainActor.run {
                guard generation == self.computeGeneration else { return }
                self.report = computed.report
                self.todayReport = computed.today
                self.recent = computed.recent
                self.listedCount = computed.listedCount
                self.chart = computed.chart
                self.appless = computed.appless
                self.knownApps = computed.apps
            }
        }
    }

    struct Computed: Sendable {
        var report: InsightsReport
        var today: InsightsReport
        var recent: [InsightsSessionItem]
        var listedCount: Int
        var chart: InsightsChartSeries
        var appless: InsightsAppCoverage
        var apps: [AppRef]
    }

    nonisolated static func compute(
        rows: [InsightsRow],
        analyses: [UUID: AnalysisRecord],
        range: InsightsRange,
        settings: InsightsConfig,
        query: String,
        category: String? = nil,
        app: String? = nil,
        history: InsightsSessionText.Index? = nil,
        keepsHistory: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Computed {
        let report = InsightsAggregator.report(rows: rows, analyses: analyses, range: range, config: settings, now: now, calendar: calendar)
        let today = InsightsAggregator.report(
            rows: rows, analyses: analyses, range: .today, config: settings, now: now, calendar: calendar, dailyDays: 7
        )
        let inRange = InsightsAggregator.rows(rows, in: range, now: now, calendar: calendar)
        let listed = app == nil ? inRange : InsightsAggregator.rows(rows, in: range, now: now, calendar: calendar, bundleID: app)
        let recent = InsightsAggregator.recent(
            listed, analyses: analyses, matching: query, categories: settings.categoryList, inCategory: category,
            history: history, config: settings, historyEnabled: keepsHistory
        )
        var seen = Set<String>()
        let apps = rows.reversed().compactMap { row -> AppRef? in
            guard let app = row.app, let id = app.bundleID, seen.insert(id.lowercased()).inserted else { return nil }
            return app
        }
        return Computed(
            report: report, today: today, recent: Array(recent.prefix(recentLimit)), listedCount: recent.count,
            chart: InsightsAggregator.wpmSeries(rows, range: range, now: now, calendar: calendar),
            appless: InsightsAppCoverage(inRange),
            apps: apps
        )
    }

    /// Search runs 250 ms after the last keystroke.
    func searchChanged() {
        searchDebounce?.cancel()
        searchDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.recompute()
        }
    }

    var isEmpty: Bool { rows.isEmpty }

    /// Where analysis text goes, for the privacy copy.
    var analysisIsRemote: Bool { !analysisLLM.keepsDataOnDevice }

    // MARK: Settings

    /// The one way Privacy & data writes config (Insights settings, session
    /// history, and anything else it holds): saved through `AppState.save`,
    /// with a failure shown in the pane's status line.
    @discardableResult
    func updateConfig(_ mutate: @escaping (inout VoxConfig) -> Void) -> String? {
        let error = saveConfig(mutate)
        if let error { statusMessage = error }
        return error
    }

    @discardableResult
    func updateSettings(_ mutate: @escaping (inout InsightsConfig) -> Void) -> String? {
        updateConfig { config in
            var insights = config.insights ?? InsightsConfig()
            mutate(&insights)
            if let override = insights.analysisLLM, override.isEmpty { insights.analysisLLM = nil }
            config.insights = insights
        }
    }

    func setExclusion(_ exclusion: AppExclusion) {
        updateSettings { insights in
            var list = insights.excludedApps ?? []
            if let index = list.firstIndex(where: { $0.bundleID.caseInsensitiveCompare(exclusion.bundleID) == .orderedSame }) {
                list[index] = exclusion
            } else {
                list.append(exclusion)
            }
            // A rule with both switches off is no rule.
            list.removeAll { $0.excludeFromInsights != true && $0.skipSessionHistory != true }
            insights.excludedApps = list.isEmpty ? nil : list
        }
    }

    func removeExclusion(bundleID: String) {
        updateSettings { insights in
            insights.excludedApps?.removeAll { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }
            if insights.excludedApps?.isEmpty == true { insights.excludedApps = nil }
        }
    }

    /// Prompts for an application bundle and returns its id and name.
    func chooseApp() -> AppRef? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.prompt = "Exclude"
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
            let id = bundle.bundleIdentifier
        else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        return AppRef(bundleID: id, name: name)
    }

    // MARK: Analysis

    var isAnalyzing: Bool { activity != .idle }

    /// Runs the pass now over pending rows (the "Analyze now" button).
    func analyzeNow() {
        runManual { llm in await self.performAnalysis(ids: nil, limit: nil, manual: true, llm: llm) }
    }

    /// Re-runs the pass over the sessions History lists (its range, search
    /// and filters), newest first, so one category or app can be re-run.
    /// Privacy & data shows that scope next to the button (`historyScope`).
    func reanalyzeListed(limit: Int = 25) {
        let ids = Array(recent.prefix(limit).map(\.id))
        runManual { llm in await self.performAnalysis(ids: ids, limit: nil, manual: true, llm: llm) }
    }

    /// What History lists now, in words ("Month · Mail · search “boiler”"),
    /// for actions on another pane that work on that list.
    var historyScope: String {
        var parts = [range.title]
        if let category = categoryFilter { parts.append(category) }
        if let id = appFilter {
            parts.append(knownApps.first { $0.bundleID?.caseInsensitiveCompare(id) == .orderedSame }?.name ?? id)
        }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { parts.append("search “\(query)”") }
        return parts.joined(separator: " · ")
    }

    func cancelAnalysis() {
        analysisTask?.cancel()
    }

    /// Offscreen renders only: show the queue as waiting.
    func previewQueueState(_ state: InsightsAnalysisQueue.State) { queueState = state }

    /// "Waiting for a quiet moment · …" while background work is pending
    /// but not safe to run; nil otherwise.
    var waitingMessage: String? {
        guard case .waiting(let reasons) = queueState, !reasons.isEmpty, !isAnalyzing else { return nil }
        return "Waiting for a quiet moment · " + reasons.map(\.summary).joined(separator: " · ")
    }

    /// The idle schedule also waits for the user to step away; after-each
    /// only for the quiet period.
    static func queuePolicy(for settings: InsightsConfig) -> InsightsAnalysisQueuePolicy {
        InsightsAnalysisQueuePolicy(requireUserIdle: settings.schedule == .idle)
    }

    private func updateQueueSchedule(firstCheckAfter delay: TimeInterval = 0) {
        queue.policy = Self.queuePolicy(for: settings)
        if backgroundAnalysisAllowed, settings.analysisEnabled, settings.schedule != .manual {
            queue.start()
            queue.poke(after: delay)
        } else {
            queue.stop()
        }
    }

    /// A button press: runs unless a dictation, memory pressure or the
    /// model check is in the way, and says which.
    private func runManual(_ body: @escaping @MainActor (LLMConfig) async -> AnalysisBatchOutcome) {
        Task {
            switch await queue.runManual(body) {
            case .deferred(let reasons):
                statusMessage = "Not now: " + reasons.map(\.summary).joined(separator: " · ")
            case .busy:
                statusMessage = queue.isChecking
                    ? "Checking whether now is a good time to analyze. Try again in a moment."
                    : "Analysis is already running."
            default:
                break
            }
        }
    }

    /// Analysed sessions without a category from the current list.
    /// What "Re-categorise with the LLM" would process: all time, apps
    /// still in Insights, not sorted by hand. Not limited to the range.
    var uncategorized: Int {
        InsightsAggregator.recategorizable(rows, analyses: analyses, config: settings).count
    }

    /// Asks the LLM for a category from each session's stored topic and
    /// summary (no transcript is read), for sessions analysed before
    /// categories existed or whose category was removed from the list.
    func recategorize() {
        runManual { llm in await self.performAnalysis(ids: nil, limit: nil, manual: true, categoriesOnly: true, llm: llm) }
    }

    /// One pass. The queue decides when (`InsightsAnalysisQueue`); this only
    /// runs it and reports progress. `.failed` means no progress was made
    /// (endpoint down, every request failed), so the queue stops draining.
    private func performAnalysis(
        ids: [UUID]?, limit: Int?, manual: Bool, categoriesOnly: Bool = false, llm: LLMConfig
    ) async -> AnalysisBatchOutcome {
        guard analysisTask == nil, !isDictating() else { return .cancelled }
        guard manual || settings.analysisEnabled else { return .finished }
        let config = loadConfig()
        // Only the modes' own models get the user's keep_alive back.
        let modeModels = config.llmModeEndpoints
        let store = store
        let paths = paths
        let insightsConfig = config.insightsSettings
        let analyzer = InsightsAnalyzer(
            store: store,
            llm: llm,
            config: insightsConfig,
            transcripts: { InsightsAnalyzer.transcripts(from: (try? SessionHistory(paths: paths, limit: nil).entries()) ?? []) }
        )
        // From the rows already in memory: no file I/O on the main actor.
        // The analyzer re-reads the files itself, off the main actor.
        let total: Int
        if categoriesOnly {
            total = InsightsAggregator.recategorizable(rows, analyses: analyses, config: insightsConfig).count
        } else if let ids {
            let allowed = Set(rows.filter { InsightsAggregator.isAnalyzable($0, config: insightsConfig) }.map(\.id))
            total = ids.filter { allowed.contains($0) }.count
        } else {
            total = InsightsAggregator.pendingIDs(rows, analyses: analyses, config: insightsConfig, limit: limit).count
        }
        guard total > 0 else {
            if manual { statusMessage = categoriesOnly ? "Every analysed session already has a category." : "Nothing to analyze." }
            return .finished
        }
        activity = .running(done: 0, total: total)
        statusMessage = nil
        // The model lives as long as the app, so capturing it strongly here
        // is fine and keeps the hops simple.
        let work = Task.detached(priority: .background) { () -> (message: String, outcome: AnalysisBatchOutcome) in
            do {
                let onProgress: @Sendable (InsightsAnalyzer.Outcome) -> Void = { progress in
                    let done = progress.analyzed + progress.failed + progress.retrying + progress.skipped + progress.keptPrevious
                    Task { @MainActor in self.activity = .running(done: done, total: total) }
                }
                if categoriesOnly {
                    let outcome = try await analyzer.recategorize(onProgress: onProgress)
                    var parts = ["\(outcome.analyzed) re-categorised from stored topics and summaries"]
                    if outcome.failed > 0 { parts.append("\(outcome.failed) left on keyword rules") }
                    if outcome.cancelled { parts.append("paused for dictation") }
                    if !outcome.cancelled { await InsightsAnalyzer.reassertKeepAlive(llm, modeModels: modeModels) }
                    return (parts.joined(separator: " · "), outcome.cancelled ? .cancelled : .finished)
                }
                let outcome = try await analyzer.run(ids: ids, limit: limit, onProgress: onProgress)
                if !outcome.cancelled { await InsightsAnalyzer.reassertKeepAlive(llm, modeModels: modeModels) }
                let result: AnalysisBatchOutcome = outcome.cancelled ? .cancelled : outcome.analyzed > 0 ? .finished : .failed
                return (Self.describe(outcome), result)
            } catch {
                let message = (error as? VoxError).map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: " ") }
                    ?? error.localizedDescription
                return (message, .failed)
            }
        }
        let task = Task { () -> AnalysisBatchOutcome in
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            self.analysisTask = nil
            self.activity = .idle
            self.statusMessage = result.message
            // Current rows before the queue asks what's still pending.
            await self.reload()
            self.recordingsDidChange()
            return result.outcome
        }
        analysisTask = task
        // The queue cancels the task it's awaiting in; pass that on.
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated static func describe(_ outcome: InsightsAnalyzer.Outcome) -> String {
        var parts = ["\(outcome.analyzed) analyzed"]
        if outcome.retrying > 0 { parts.append("\(outcome.retrying) will retry") }
        if outcome.failed > 0 { parts.append("\(outcome.failed) failed") }
        if outcome.skipped > 0 { parts.append("\(outcome.skipped) skipped (no transcript)") }
        if outcome.keptPrevious > 0 { parts.append("\(outcome.keptPrevious) re-analysis failed, previous result kept") }
        if outcome.cancelled { parts.append("paused for dictation") }
        return parts.joined(separator: " · ")
    }

    // MARK: Recent sessions

    /// Puts a session's text on the clipboard (Copy on a row, or a tab).
    func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Moves a session to another category by hand: fixes the stats, and if
    /// the previous category was the LLM's, counts as its miss.
    func setCategory(_ id: UUID, to category: String) {
        guard var record = analyses[id], record.status == .analyzed else { return }
        let previous = InsightsCategories.effective(record, in: settings.categoryList)
        guard previous != category else { return }
        if record.categorySource == .llm || record.categorySource == .llmFromSummary {
            record.categoryVerdict = false
            record.categoryJudged = previous
        }
        record.category = category
        record.categorySource = .user
        save(record)
    }

    /// Saves the category list (`nil` restores the defaults). Sessions in a
    /// removed category fall back to keyword rules at once.
    func setCategories(_ names: [String]?) {
        let normalized = names.map(InsightsCategories.normalize)
        updateSettings { $0.categories = normalized == InsightsCategories.defaultList ? nil : normalized }
        if let filter = categoryFilter, !(normalized ?? InsightsCategories.defaultList).contains(filter) {
            categoryFilter = nil
        }
    }

    // MARK: Ideal outputs (gold corpus)

    /// Whether the delivered text can be marked as is: an LLM mode ran
    /// and succeeded, so the output is the mode's.
    func canMarkIdeal(_ item: InsightsSessionItem) -> Bool {
        guard let text = item.text, text.modeFailure == nil, text.original != nil else { return false }
        return item.row.modeKind == .llm && item.row.success != false
    }

    /// Whether the owner can write an ideal for it (any dictation with text).
    func canEditIdeal(_ item: InsightsSessionItem) -> Bool {
        item.text != nil && item.row.success != false
    }

    /// The mode an ideal for `item` is for: the saved ideal's own mode;
    /// for a new one, its own LLM mode, otherwise the default mode when
    /// that's an LLM mode, otherwise Smooth.
    func idealMode(for item: InsightsSessionItem) -> String {
        if let saved = ideals[item.id] { return saved.mode }
        if item.row.modeKind == .llm, let mode = item.row.mode { return mode }
        let config = loadConfig()
        if config.mode(named: config.defaultMode)?.kind == .llm { return config.defaultMode }
        return ModeDefinition.smooth.name
    }

    /// Saves `text` (or, with nil, the delivered output) as the ideal for
    /// `item`. Reads the session fresh, off the main actor. Marking (no
    /// text) only ever adds: an ideal saved meanwhile (by `vox gold add`,
    /// say) is kept. An edit revises only the revision the editor opened
    /// (`openedRevision`, nil when none was saved), and takes the session's
    /// current raw transcript, which the editor showed.
    func saveIdeal(_ item: InsightsSessionItem, text: String? = nil, openedRevision: Int? = nil) {
        let paths = paths
        let id = item.id
        let app = item.row.app
        let mode = idealMode(for: item)
        idealError = nil
        Task.detached(priority: .userInitiated) {
            let stamp = EraseGeneration(paths: paths).capture()
            let message: String?
            do {
                guard let entry = try SessionHistory(paths: paths, limit: nil).entries().first(where: { $0.id == id }),
                    let gold = GoldCase(session: entry, ideal: text ?? entry.transcript, source: text == nil ? .marked : .edited, mode: mode, app: app)
                else { throw VoxError.config("This dictation is no longer in session history.") }
                let policy: GoldStore.SavePolicy = text == nil ? .createOnly : .revise(expected: openedRevision)
                switch try GoldStore(paths: paths).save(gold, begunAt: stamp, policy: policy) {
                case .added, .revised, .unchanged: message = nil
                case .alreadySaved: message = "An ideal was already saved for this dictation; it's kept as it was."
                case .conflict(let saved):
                    message = "This ideal changed elsewhere (now revision \(saved.revision)); your edit wasn't saved. Edit it again to start from the latest."
                case .notSaved: message = "Not saved: session history was cleared, or the ideal removed, meanwhile."
                }
            } catch {
                message = "Couldn't save the ideal: \((error as? VoxError)?.message ?? error.localizedDescription)"
            }
            await MainActor.run {
                self.idealError = message
                self.recordingsDidChange()
            }
        }
    }

    func removeIdeal(_ id: UUID) {
        let paths = paths
        Task.detached(priority: .userInitiated) {
            _ = try? GoldStore(paths: paths).remove(id)
            await MainActor.run { self.recordingsDidChange() }
        }
    }

    /// Privacy & data's Delete.
    func deleteAllIdeals() {
        let paths = paths
        Task.detached(priority: .userInitiated) {
            _ = try? GoldStore(paths: paths).removeAll()
            await MainActor.run {
                self.recordingsDidChange()
                self.evaluationModel.resultsDeleted()
            }
        }
    }

    /// Privacy & data's Delete: outputs, run log and picks. A batch still
    /// running drops what it would write (`.evalResultsDeleted`).
    func deleteEvaluationData() {
        let paths = paths
        Task.detached(priority: .userInitiated) {
            try? EvalResultsStore(paths: paths).removeAll()
            try? PickStore(paths: paths).removeAll()
            await MainActor.run {
                self.recordingsDidChange()
                self.evaluationModel.resultsDeleted()
            }
        }
    }

    private func save(_ record: AnalysisRecord) {
        analyses[record.id] = record
        recompute()
        let store = store
        Task.detached(priority: .userInitiated) {
            do {
                try store.appendAnalysis(record)
            } catch {
                await MainActor.run { self.statusMessage = error.localizedDescription }
            }
        }
    }

    // MARK: Data management

    func deleteAll() {
        analysisTask?.cancel()
        do {
            try store.deleteAll()
            // Ideals keep their text but no longer say the app.
            _ = try? GoldStore(paths: paths).forgetApp(bundleID: nil)
            // A set-aside history is old transcripts nobody can see: it goes
            // with "delete all" too. The current history stays.
            let backups = SessionHistory(paths: paths, limit: nil).deleteCorruptBackups()
            statusMessage = backups > 0
                ? "Insights data and the set-aside session history deleted. Current session history was not touched."
                : "Insights data deleted. Session history was not touched."
        } catch {
            statusMessage = error.localizedDescription
        }
        refresh()
    }

    func dismissHistoryBackupNotice() {
        dismissedBackupNotices.formUnion(historyBackups.map(\.lastPathComponent))
        UserDefaults.standard.set(Array(dismissedBackupNotices), forKey: Self.dismissedBackupNoticesKey)
    }

    /// Privacy & data's Delete (confirmed first).
    func deleteHistoryBackups() {
        let paths = paths
        Task.detached(priority: .userInitiated) {
            let deleted = SessionHistory(paths: paths, limit: nil).deleteCorruptBackups()
            await MainActor.run {
                self.statusMessage = "Deleted the set-aside session history (\(deleted) file\(deleted == 1 ? "" : "s"))."
                self.recordingsDidChange()
            }
        }
    }

    /// Removes existing rows and analyses for one app (offered when it is
    /// excluded, since the rule only covers new dictations otherwise).
    func forgetApp(bundleID: String) {
        analysisTask?.cancel()
        let store = store
        let paths = paths
        Task.detached(priority: .userInitiated) {
            try? store.forget { $0.app?.bundleID?.caseInsensitiveCompare(bundleID) == .orderedSame }
            _ = try? GoldStore(paths: paths).forgetApp(bundleID: bundleID)
            await MainActor.run { self.refresh() }
        }
    }

    // MARK: Recordings

    /// Saved through `updateConfig` (`AppState.save`); the config change
    /// then sweeps, so switching to off deletes every kept recording (the
    /// view confirms that first).
    func setKeepRecordings(_ retention: RecordingRetention) {
        // Off is written as "off": a missing key means "not set" and never
        // deletes anything (see `RecordingStore.sweep`).
        // "Not set" is only shown, never written.
        guard retention != .notSet else { return }
        updateConfig { $0.output.keepRecordings = retention }
    }

    func deleteAllRecordings() {
        stopPlayback()
        retranscriptions = [:]
        let store = recordingStore
        Task.detached(priority: .userInitiated) {
            let deleted = store.deleteAll()
            await MainActor.run {
                self.statusMessage = "Deleted \(deleted) recording\(deleted == 1 ? "" : "s"). Session history was not touched."
                self.recordingsDidChange()
            }
        }
    }

    // MARK: Flags (FR-6.1, 6.2)

    /// Renders only: issues to show instead of the store's.
    var previewIssues: [UUID: FlaggedIssue]?

    func setPreviewIssues(_ issues: [UUID: FlaggedIssue]) {
        previewIssues = issues
        self.issues = issues
    }

    /// Flags a History row; `said` is the optional "What did you say?".
    func flag(_ item: InsightsSessionItem, said: String) {
        let paths = paths
        let id = item.id
        let app = item.row.app?.bundleID
        Task.detached(priority: .userInitiated) {
            let message: String?
            do {
                if let result = try IssueStore(paths: paths).flag(id, said: said, app: app) {
                    message = result.issue.instant?.smoothSuspect == true
                        ? "Flagged. Smooth may have dropped words; the issue lists them."
                        : "Flagged."
                } else {
                    message = "Session history was cleared while flagging; nothing was saved."
                }
            } catch {
                message = "Couldn't flag it: \(error)"
            }
            await MainActor.run {
                self.statusMessage = message
                self.recordingsDidChange()
            }
        }
    }

    func unflag(_ id: UUID) {
        let paths = paths
        Task.detached(priority: .userInitiated) {
            let message: String?
            do {
                try IssueStore(paths: paths).unflag(id)
                message = "Unflagged. Its kept clip was deleted."
            } catch {
                message = "Couldn't unflag it: \(error)"
            }
            await MainActor.run {
                self.statusMessage = message
                self.recordingsDidChange()
            }
        }
    }

    func deleteFlaggedClips() {
        let paths = paths
        Task.detached(priority: .userInitiated) {
            let message: String
            do {
                let deleted = try IssueStore(paths: paths).deleteFlaggedClips()
                message = "Deleted \(deleted) flagged clip\(deleted == 1 ? "" : "s"). The flags were kept."
            } catch {
                message = "Couldn't delete flagged clips: \(error.localizedDescription)"
            }
            await MainActor.run {
                self.statusMessage = message
                self.recordingsDidChange()
            }
        }
    }

    func revealIssuesFolder() {
        let folder = paths.privateData.issuesDirectory
        NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: folder.path) ? folder : paths.supportDirectory])
    }

    func recordingURL(_ id: UUID) -> URL? {
        recordedSessions.contains(id) ? recordingStore.url(for: id) : nil
    }

    func togglePlayback(_ id: UUID) {
        if playing == id {
            stopPlayback()
            return
        }
        stopPlayback()
        guard let url = recordingURL(id) else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            let delegate = PlayerDelegate { [weak self] in
                Task { @MainActor in if self?.playing == id { self?.stopPlayback() } }
            }
            player.delegate = delegate
            player.play()
            self.player = player
            playerDelegate = delegate
            playing = id
        } catch {
            statusMessage = "Couldn't play the recording: \(error.localizedDescription)"
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playerDelegate = nil
        playing = nil
    }

    /// Runs a session's recording through `model` and shows the result next
    /// to its text. Nothing in history changes.
    func retranscribe(_ id: UUID, with model: String) {
        guard let url = recordingURL(id) else { return }
        guard !isDictating() else {
            retranscriptions[id] = Retranscription(model: model, state: .failed("Finish dictating first."))
            return
        }
        guard !isRetranscribing else { return }
        retranscriptions[id] = Retranscription(model: model, state: .running)
        let run = retranscriber
        let config = loadConfig()
        let paths = paths
        let token = WhisperEngine.CancelToken()
        retranscribeToken = token
        Task {
            do {
                // Off the main actor: whisper runs on the engine's queue and
                // nothing here waits on it from main.
                let output = try await Task.detached(priority: .userInitiated) {
                    // The prompt the dictation actually used, from its words
                    // sidecar, so the comparison isn't skewed by a corpus
                    // refresh since; the current config's only without one.
                    let prompt: Retranscriber.PromptChoice = WordsStore(paths: paths).read(id: id)
                        .map { $0.prompt.map { .exact($0) } ?? .none } ?? .dictation
                    return try await run(url, model, config, prompt, token)
                }.value
                guard self.retranscriptions[id]?.model == model else { return }
                self.retranscriptions[id] = Retranscription(
                    model: model, state: .done(output.text), sidecar: output.sidecar
                )
            } catch {
                guard self.retranscriptions[id]?.model == model else { return }
                let voxError = error as? VoxError
                let message = voxError?.code == .cancelled
                    ? "Stopped so a dictation could run. Try again when it's done."
                    : voxError.map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: ". ") }
                        ?? error.localizedDescription
                self.retranscriptions[id] = Retranscription(model: model, state: .failed(message))
            }
        }
    }

    func dismissRetranscription(_ id: UUID) {
        if retranscriptions[id]?.state == .running { cancelRetranscription() }
        retranscriptions[id] = nil
    }

    /// The user chose the re-transcription over the session's original
    /// transcript: it replaces the original transcript in history. The
    /// pasted text is never rewritten.
    func replaceOriginal(_ id: UUID) {
        guard let result = retranscriptions[id], case .done(let text) = result.state else { return }
        let paths = paths
        Task.detached(priority: .userInitiated) {
            // What was pasted at the time (`transcript`), the model that
            // transcribed it, the stats row and any analysis stay as they
            // were: only whisper's text is replaced, and the entry says so.
            // The words sidecar is rewritten for the new text in the same
            // locked update.
            let updated = try? SessionHistory(paths: paths, limit: nil).update(id: id, words: result.sidecar) { entry in
                entry.rawTranscript = text
                entry.retranscribedWith = result.model
                entry.retranscribedAt = Date()
            }
            await MainActor.run {
                if updated == true {
                    self.retranscriptions[id] = nil
                } else {
                    self.statusMessage = "That session is no longer in history."
                }
                self.refresh()
            }
        }
    }

    func deleteSummaries() {
        analysisTask?.cancel()
        try? store.forgetAnalyses()
        refresh()
    }

    /// Saves the Insights report for `range` (chosen where the export is
    /// started, not inherited from another pane).
    func exportJSON(range: InsightsRange) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "vox-insights-\(range.rawValue).json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let export = InsightsAggregator.report(rows: rows, analyses: analyses, range: range, config: settings)
            let data = try VoxJSON.encoder(pretty: true).encode(export)
            try data.write(to: url, options: .atomic)
        } catch {
            statusMessage = "Export failed: \(error.localizedDescription)"
        }
    }
}

/// A re-transcription shown in Recent sessions.
struct Retranscription: Equatable {
    enum State: Equatable {
        case running
        case done(String)
        case failed(String)
    }

    var model: String
    var state: State
    /// The new text's words sidecar, filed if the user replaces the original.
    var sidecar: WordsSidecar? = nil
}

private final class PlayerDelegate: NSObject, AVAudioPlayerDelegate {
    let onFinish: () -> Void

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }
}

extension InsightsModel: InsightsAnalysisWork {
    var hasPendingAnalysis: Bool {
        settings.analysisEnabled
            && !InsightsAggregator.pendingIDs(rows, analyses: analyses, config: settings, limit: 1).isEmpty
    }

    func analysisCandidates() -> [LLMConfig] { loadConfig().insightsAnalysisCandidates }

    func runAnalysisBatch(using llm: LLMConfig) async -> AnalysisBatchOutcome {
        // The two never share Ollama: an evaluation batch finishes first
        // (the queue treats this as a deferral and tries again).
        if evaluation.isRunning { return .cancelled }
        return await performAnalysis(ids: nil, limit: Self.batchSize, manual: false, llm: llm)
    }
}
