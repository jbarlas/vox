import AppKit
import Combine
import Foundation
import VoxKit

/// The data object behind every Insights view (Settings pane, Privacy & data,
/// popover Today card). The views only ever see this, never `AppState`, so
/// they can move into a standalone window later unchanged.
///
/// Owns the background analysis task. Nothing here can affect a dictation:
/// every file and LLM error ends up in `statusMessage`, and
/// `dictationWillStart()` cancels any in-flight analysis so Ollama and
/// whisper.cpp never compete for the GPU.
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
    @Published private(set) var statusMessage: String?
    /// Apps seen in the stats, for the "Add app" menu in Privacy & data.
    @Published private(set) var knownApps: [AppRef] = []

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
    /// `output.keep_session_history`, for why a session's text isn't kept.
    private var keepsHistory = true
    private var analysisTask: Task<Void, Never>?
    private var idleTimer: Task<Void, Never>?
    private var lastCompaction: Date?
    /// Bumped per recompute, so a slow background pass that finishes after a
    /// newer one cannot overwrite its results.
    private var computeGeneration = 0
    private var searchDebounce: Task<Void, Never>?
    /// Compaction (retention) runs at most this often while the app stays up.
    static let compactionInterval: TimeInterval = 24 * 3600

    /// Idle delay before the background pass, shortened when a backlog builds
    /// up so entries are analysed before they could age out of history.
    static let idleDelay: TimeInterval = 60
    static let backlogIdleDelay: TimeInterval = 15
    static let backlogThreshold = 25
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
        let config = loadConfig()
        self.settings = config.insightsSettings
        self.analysisLLM = config.insightsSettings.effectiveLLM(base: config.llm)
        let empty = InsightsAggregator.report(rows: [], analyses: [:], range: .week)
        self.report = empty
        self.todayReport = empty
    }

    // MARK: Lifecycle hooks (called by AppState)

    /// On launch: one-time backfill from session history, retention
    /// compaction, then the first load.
    func launch() {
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
                self.scheduleBackgroundAnalysis()
            }
        }
    }

    /// A hotkey press or popover start: stop any analysis immediately.
    func dictationWillStart() {
        idleTimer?.cancel()
        idleTimer = nil
        analysisTask?.cancel()
    }

    func dictationDidFinish() {
        compactIfDue()
        refresh()
        scheduleBackgroundAnalysis(justFinished: true)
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
        settings = config.insightsSettings
        if retentionChanged, let days = settings.retentionDays {
            let store = store
            Task.detached(priority: .utility) {
                try? store.compact(retentionDays: days)
                await MainActor.run { self.refresh() }
            }
        }
        analysisLLM = config.insightsSettings.effectiveLLM(base: config.llm)
        keepsHistory = config.output.keepSessionHistory
        if !settings.analysisEnabled { analysisTask?.cancel() }
        recompute()
    }

    // MARK: Data

    func refresh() {
        let store = store
        let paths = paths
        Task.detached(priority: .userInitiated) {
            let rows = store.rows()
            let analyses = store.analyses()
            let history = InsightsSessionText.Index((try? SessionHistory(paths: paths, limit: nil).entries()) ?? [])
            await MainActor.run {
                self.rows = rows
                self.analyses = analyses
                self.history = history
                self.recompute()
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
    var analysisIsRemote: Bool { !analysisLLM.isLoopbackEndpoint }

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
        startAnalysis(ids: nil, limit: nil, manual: true)
    }

    /// Re-runs the pass over the sessions History lists (its range, search
    /// and filters), newest first, so one category or app can be re-run.
    /// Privacy & data shows that scope next to the button (`historyScope`).
    func reanalyzeListed(limit: Int = 25) {
        let ids = recent.prefix(limit).map(\.id)
        startAnalysis(ids: Array(ids), limit: nil, manual: true)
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

    private func scheduleBackgroundAnalysis(justFinished: Bool = false) {
        idleTimer?.cancel()
        idleTimer = nil
        guard settings.analysisEnabled else { return }
        switch settings.schedule {
        case .manual:
            return
        case .afterEach where justFinished:
            startAnalysis(ids: nil, limit: Self.batchSize, manual: false)
        case .afterEach, .idle:
            let pending = report.analysis.pending
            let delay = pending >= Self.backlogThreshold ? Self.backlogIdleDelay : Self.idleDelay
            idleTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.startAnalysis(ids: nil, limit: Self.batchSize, manual: false)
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
        startAnalysis(ids: nil, limit: nil, manual: true, categoriesOnly: true)
    }

    private func startAnalysis(ids: [UUID]?, limit: Int?, manual: Bool, categoriesOnly: Bool = false) {
        guard analysisTask == nil, !isDictating() else { return }
        guard manual || settings.analysisEnabled else { return }
        let config = loadConfig()
        let llm = config.insightsSettings.effectiveLLM(base: config.llm)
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
            return
        }
        activity = .running(done: 0, total: total)
        statusMessage = nil
        // The model lives as long as the app, so capturing it strongly here
        // is fine and keeps the hops simple.
        let work = Task.detached(priority: .background) { () -> (message: String, continueBacklog: Bool) in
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
                    return (parts.joined(separator: " · "), false)
                }
                let outcome = try await analyzer.run(ids: ids, limit: limit, onProgress: onProgress)
                return (Self.describe(outcome), !manual && !outcome.cancelled && outcome.analyzed > 0)
            } catch {
                let message = (error as? VoxError).map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: " ") }
                    ?? error.localizedDescription
                return (message, false)
            }
        }
        analysisTask = Task {
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            self.analysisTask = nil
            self.activity = .idle
            self.statusMessage = result.message
            self.refresh()
            // Keep chipping away at a backlog in idle batches.
            if result.continueBacklog { self.scheduleBackgroundAnalysis() }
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
            statusMessage = "Insights data deleted. Session history was not touched."
        } catch {
            statusMessage = error.localizedDescription
        }
        refresh()
    }

    /// Removes existing rows and analyses for one app (offered when it is
    /// excluded, since the rule only covers new dictations otherwise).
    func forgetApp(bundleID: String) {
        analysisTask?.cancel()
        let store = store
        Task.detached(priority: .userInitiated) {
            try? store.forget { $0.app?.bundleID?.caseInsensitiveCompare(bundleID) == .orderedSame }
            await MainActor.run { self.refresh() }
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
