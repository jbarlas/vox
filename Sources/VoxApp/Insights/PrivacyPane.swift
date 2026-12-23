import AppKit
import SwiftUI
import VoxKit

/// Vox window › Privacy & data: every control over what Vox keeps — session
/// history, Insights collection, the optional LLM analysis and its
/// categories, per-app rules, retention — and the actions on that data
/// (export, re-analyze, delete). The History feed and Insights stay
/// read-only. Every config change here goes through
/// `InsightsModel.updateConfig`/`updateSettings` (one save path, one place a
/// failure shows); `state` is read for session history and its actions.
struct PrivacyPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var model: InsightsModel
    /// Opens History, where Re-analyze's scope is set.
    var showHistory: () -> Void = {}
    /// Opens the Apps pane, where each app's rules sit with its mode and output.
    var showApps: () -> Void = {}

    @State private var overrideBaseURL = ""
    @State private var overrideModel = ""
    @State private var overrideKeyVar = ""
    @State private var overrideError: String?
    /// Set when an app was just excluded from Insights, to offer deleting
    /// what was already recorded for it.
    @State private var showingCategories = false

    private var settings: InsightsConfig { model.settings }

    var body: some View {
        VoxPane(
            title: "Privacy & data",
            subtitle: "Everything here is stored only on this Mac. Stats keep no text; session history keeps what you dictated."
        ) {
            if !model.eraseFailures.isEmpty {
                eraseFailureNotice
            }
            yourData
            categories
            sessionHistory
            recordings
            collection
            analysis
            exclusions
            retention
        }
        .onAppear(perform: loadOverrideFields)
        .sheet(isPresented: $showingCategories) {
            CategoriesSheet(model: model, isPresented: $showingCategories)
        }
    }

    // MARK: Your data

    private var yourData: some View {
        SettingsCard("Your Insights data") {
            HStack(spacing: 8) {
                // Export asks for its range; Re-analyze works on what History
                // lists, and says so below.
                Menu {
                    ForEach([InsightsRange.today, .week, .month, .all]) { range in
                        Button(range.title) { model.exportJSON(range: range) }
                    }
                } label: {
                    Label("Export JSON…", systemImage: "square.and.arrow.up")
                }
                .voxMenuCapsule()
                .help("Saves the Insights report for the range you pick as JSON")
                if model.isAnalyzing {
                    ProgressView().controlSize(.small)
                    Button("Stop") { model.cancelAnalysis() }
                } else {
                    Button { model.reanalyzeListed() } label: {
                        Label("Re-analyze listed", systemImage: "arrow.clockwise")
                    }
                    // Manual runs bypass the analysis switch, so the button
                    // is off while that switch is: it never sends text then.
                    .disabled(!settings.analysisEnabled || model.recent.isEmpty)
                    .help(
                        settings.analysisEnabled
                            ? "Runs the LLM pass again over up to 25 of the sessions History lists."
                            : "Turn on LLM analysis below to re-analyze sessions."
                    )
                    if model.uncategorized > 0, settings.analysisEnabled {
                        Button { model.recategorize() } label: {
                            Label("Re-categorise with the LLM", systemImage: "tag")
                        }
                        .help("\(InsightsFormat.count(model.uncategorized, "session")) (all time) were sorted by keyword rules. Sends only the stored topic and summary of each, never the transcript.")
                    }
                }
                Spacer(minLength: 8)
                Button(role: .destructive) {
                    DestructiveAlert.confirm(.deleteInsightsData) { model.deleteAll() }
                } label: {
                    Label("Delete…", systemImage: "trash")
                }
                .help("Delete all Insights data")
            }
            .voxButton(size: .small)
            Text(dataLine).font(.caption).foregroundStyle(VoxTheme.secondaryText)
            if settings.analysisEnabled {
                HStack(spacing: 4) {
                    Text("Re-analyze runs on up to 25 sessions History lists: \(model.historyScope).")
                    Button("Change in History") { showHistory() }
                        .voxLink()
                }
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
            }
            if let message = model.statusMessage {
                Text(message).font(.caption).foregroundStyle(VoxTheme.secondaryText)
            }
        }
    }

    private var dataLine: String {
        let status = model.report.analysis
        var line = "Stored only on this Mac · \(status.analyzed) analyzed · \(status.pending) pending"
        if status.failed > 0 { line += " · \(status.failed) failed" }
        if settings.analysisEnabled { line += " · \(model.analysisLLM.model)" }
        return line
    }

    // MARK: Categories

    private var categories: some View {
        SettingsCard("Categories") {
            HStack(alignment: .top) {
                Text(settings.categoryList.joined(separator: " · "))
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Edit…") { showingCategories = true }
                    .voxButton(size: .small)
                    .help("Edit the category list the LLM chooses from")
            }
        }
    }

    // MARK: Session history

    private var sessionHistory: some View {
        SettingsCard("Session history") {
            Toggle(isOn: historyBinding) {
                RowLabel(title: "Keep a local transcript history", detail: "What History lists, and what search and the LLM analysis read.")
            }
            Toggle("Keep every entry (no limit)", isOn: sessionHistoryUnlimitedBinding)
            if state.config.output.sessionHistoryLimit != nil {
                LabeledContent("Entries kept") {
                    Stepper(
                        "\(sessionHistoryLimitBinding.wrappedValue)",
                        value: sessionHistoryLimitBinding,
                        in: 10...500,
                        step: 10
                    )
                }
                Text("The oldest entries go when history passes this, with their recordings. Lowering it below what history holds asks first.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.historyBackups.isEmpty {
                historyBackupRow
            }
            if !model.ideals.isEmpty || model.idealsFileUnusable {
                idealsRow
            }
            if model.evalOutputCount + model.evalPickCount > 0 {
                evaluationRow
            }
            HStack {
                Button("View session data") {
                    NSWorkspace.shared.open(state.sessionsFileURL)
                }
                .voxLink()
                .font(.caption)
                Spacer()
                Button("Clear history now…") {
                    DestructiveAlert.confirm(.clearHistory(entries: state.history.count, recordings: model.recordingUsage.count)) {
                        state.clearHistory()
                    }
                }
                    .voxButton(size: .small)
                    .disabled(state.history.isEmpty)
            }
        }
    }

    /// An erase of data derived from history or recordings that kept
    /// failing (a file Vox can't remove, a permission changed by hand).
    /// Vox stopped retrying so it doesn't keep deleting; new data is saved
    /// as usual meanwhile.
    private var eraseFailureNotice: some View {
        SettingsCard("Some deleted data is still on this Mac") {
            Label(
                "Vox couldn't finish deleting data it derived from your \(eraseFailureSubject) and stopped retrying. Left: \(eraseFailureItems). Check those files' permissions, then try again.",
                systemImage: "exclamationmark.triangle"
            )
            .font(.callout)
            .foregroundStyle(VoxTheme.warningText)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([state.sessionsFileURL.deletingLastPathComponent()])
                }
                .voxLink()
                .font(.caption)
                Spacer()
                Button("Try again") { model.retryErase() }
                    .voxButton(size: .small)
            }
        }
    }

    private var eraseFailureSubject: String {
        let triggers = Set(model.eraseFailures.map(\.trigger))
        let subjects = [
            triggers.contains(.historyCleared) ? "session history" : nil,
            triggers.contains(.recordingsDeleted) ? "recordings" : nil,
            triggers.contains(.flaggedClipsDeleted) ? "flagged clips" : nil,
            triggers.contains(.evalResultsDeleted) ? "evaluation results" : nil,
        ].compactMap { $0 }
        switch subjects.count {
        case 0: return "session history"
        case 1: return subjects[0]
        default: return subjects.dropLast().joined(separator: ", ") + " and " + subjects.last!
        }
    }

    private var eraseFailureItems: String {
        let items = model.eraseFailures.flatMap(\.remaining)
        return items.isEmpty ? "the erase marker (Vox couldn't record that the deletion finished)" : items.joined(separator: ", ")
    }

    /// A `sessions.json` that couldn't be read was set aside and a new
    /// history started: say so, and offer to delete it.
    private var historyBackupRow: some View {
        LabeledContent {
            HStack {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(model.historyBackups)
                }
                .voxLink()
                Button("Delete…", role: .destructive) {
                    DestructiveAlert.confirm(.deleteHistoryBackups) { model.deleteHistoryBackups() }
                }
                    .voxButton(.destructive, size: .small)
            }
        } label: {
            RowLabel(
                title: "Set-aside history",
                detail: "Vox couldn't read session history\(backupDate.map { " on \($0)" } ?? ""), so it moved the file aside and started a new one. It still holds your earlier transcripts, on this Mac only. While it is there, recordings from before are kept."
            )
        }
    }

    /// The gold corpus: ideal outputs saved from History.
    private var idealsRow: some View {
        LabeledContent {
            Button("Delete…", role: .destructive) {
                DestructiveAlert.confirm(.deleteIdeals(count: model.idealsFileUnusable ? nil : model.ideals.count)) {
                    model.deleteAllIdeals()
                }
            }
            .voxButton(.destructive, size: .small)
        } label: {
            RowLabel(
                title: model.idealsFileUnusable ? "Ideal outputs: can't be read" : "Ideal outputs: \(model.ideals.count)",
                detail: "Saved from History for evaluation, each with a copy of its transcript, so they outlast the history limit. On this Mac only; Clear history deletes them too."
            )
        }
    }

    /// The evaluation engine's outputs (model rewrites of real dictations)
    /// and blind picks.
    private var evaluationRow: some View {
        LabeledContent {
            Button("Delete…", role: .destructive) {
                DestructiveAlert.confirm(.deleteEvaluationData(outputs: model.evalOutputCount, picks: model.evalPickCount)) {
                    model.deleteEvaluationData()
                }
            }
            .voxButton(.destructive, size: .small)
        } label: {
            RowLabel(
                title: "Evaluation results: \(model.evalOutputCount) output\(model.evalOutputCount == 1 ? "" : "s"), \(model.evalPickCount) pick\(model.evalPickCount == 1 ? "" : "s")",
                detail: "Local models' rewrites of your ideal dictations, and your blind picks between them. On this Mac only; Clear history deletes them too."
            )
        }
    }

    /// From the newest backup's name (`sessions.corrupt-<UTC time>.json`).
    private var backupDate: String? {
        guard let name = model.historyBackups.last?.deletingPathExtension().lastPathComponent else { return nil }
        let stamp = String(name.dropFirst(VoxPaths.corruptSessionsPrefix.count))
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "UTC")
        parser.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        guard let date = parser.date(from: stamp) else { return nil }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: Collection

    private var collection: some View {
        SettingsCard("Collection") {
            Toggle(isOn: binding(\.enabled, default: true)) {
                RowLabel(title: "Collect usage stats", detail: "App, word count, speaking time and filler count per dictation. No audio and no transcript text.")
            }
            Toggle(isOn: binding(\.recordApp, default: true)) {
                RowLabel(title: "Record the frontmost app", detail: "Bundle ID and name of the app the text went to: the one in front for the hotkey, or the last app you used for a menu bar start.")
            }
            .disabled(!settings.isEnabled)
        }
    }

    // MARK: LLM analysis

    private var analysis: some View {
        SettingsCard("LLM analysis") {
            Toggle(isOn: binding(\.llmAnalysis, default: false)) {
                RowLabel(
                    title: "Analyze transcripts with an LLM",
                    detail: "Puts each dictation in a category from your list, with a short specific topic and a one-line summary. These are what Top categories, History and search show."
                )
            }
            destinationNote
            LabeledContent {
                VStack(alignment: .trailing, spacing: 4) {
                    PillPicker(
                        label: "Insights analysis model",
                        items: [(AnalysisModelSource.dictation, "Same as dictation (recommended)"), (.custom, "Custom")],
                        selection: modelSourceBinding
                    )
                    Text(modelSourceDetail)
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 320, alignment: .trailing)
            } label: {
                Text("Insights analysis model")
            }
            if settings.modelSource == .custom {
            LabeledContent {
                VStack(alignment: .trailing, spacing: 4) {
                    VoxTextField("Base URL (default: the modes' endpoint)", text: $overrideBaseURL)
                        .voxField()
                    VoxTextField("Model (default: \(model.analysisLLM.model))", text: $overrideModel)
                        .voxField()
                    VoxTextField("API key env var (default: none for a new URL)", text: $overrideKeyVar)
                        .voxField()
                    HStack {
                        if let overrideError {
                            Text(overrideError).font(.caption).foregroundStyle(VoxTheme.destructiveText)
                        }
                        Button("Reset") {
                            overrideBaseURL = ""
                            overrideModel = ""
                            overrideKeyVar = ""
                            applyOverride()
                        }
                        Button("Apply", action: applyOverride)
                    }
                    .controlSize(.small)
                }
                .frame(width: 320)
            } label: {
                Text("Endpoint override")
            }
            }
            LabeledContent("When to run") {
                PillPicker(
                    label: "When to run",
                    items: [(.idle, "When idle"), (.afterEach, "After each dictation"), (InsightsConfig.Schedule.manual, "Only on demand")],
                    selection: scheduleBinding
                )
            }
            LabeledContent("Status") {
                HStack {
                    Text(statusLine).foregroundStyle(VoxTheme.secondaryText)
                    if model.isAnalyzing {
                        Button("Stop") { model.cancelAnalysis() }
                    } else {
                        Button("Analyze now") { model.analyzeNow() }
                    }
                }
                .controlSize(.small)
            }
            Button("Delete all topics and summaries…") {
                DestructiveAlert.confirm(.deleteSummaries) { model.deleteSummaries() }
            }
                .voxLink()
                .font(.caption)
        }
    }

    private var modelSourceDetail: String {
        switch settings.modelSource {
        case .dictation:
            return "Uses whichever of your modes' models Ollama already has loaded (\(model.analysisLLM.model) first), so analysis never makes Ollama unload one."
        case .custom:
            return "Runs only once Ollama has this model loaded, or nothing loaded, so it never unloads another."
        }
    }

    private var modelSourceBinding: Binding<AnalysisModelSource> {
        Binding(
            get: { model.settings.modelSource },
            set: { newValue in model.updateSettings { $0.analysisModelSource = newValue } }
        )
    }

    /// Says plainly where transcript text goes.
    @ViewBuilder
    private var destinationNote: some View {
        let llm = model.analysisLLM
        if model.analysisIsRemote {
            Label(
                "Transcript text is sent to \(llm.destinationDescription) for analysis with \(llm.model). It may not stay on this Mac.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(VoxTheme.warningText)
            .font(.callout)
        } else {
            Label(
                "Runs on this Mac: \(llm.baseURL) · \(llm.model). Vox can't see a tunnel or forwarder on that port (such as ssh -L).",
                systemImage: "lock.fill"
            )
                .font(.callout)
                .foregroundStyle(VoxTheme.secondaryText)
        }
    }

    private var statusLine: String {
        if case .running(let done, let total) = model.activity {
            return "Analyzing \(done)/\(total)…"
        }
        let status = model.report.analysis
        let line = "\(status.analyzed) analyzed · \(status.pending) pending · \(status.failed) failed"
        guard let waiting = model.waitingMessage else { return line }
        return line + "\n" + waiting
    }

    private func loadOverrideFields() {
        let override = settings.analysisLLM
        overrideBaseURL = override?.baseURL ?? ""
        overrideModel = override?.model ?? ""
        overrideKeyVar = override?.apiKeyEnvVar ?? ""
    }

    private func applyOverride() {
        let trimmed = { (value: String) -> String? in
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        let baseURL = trimmed(overrideBaseURL)
        let modelName = trimmed(overrideModel)
        let keyVar = trimmed(overrideKeyVar)
        overrideError = model.updateSettings { insights in
            var override = insights.analysisLLM ?? AnalysisLLMOverride()
            override.baseURL = baseURL
            override.model = modelName
            override.apiKeyEnvVar = keyVar
            insights.analysisLLM = override
        }
    }

    // MARK: Exclusions

    private var exclusions: some View {
        SettingsCard("Per-app rules") {
            if settings.exclusions.isEmpty {
                Text("No app rules.").foregroundStyle(VoxTheme.secondaryText)
            }
            ForEach(settings.exclusions) { exclusion in
                ExclusionRow(exclusion: exclusion, model: model, onExcluded: confirmForget)
            }
            HStack {
                Button("Add app…") {
                    if let app = model.chooseApp(), let id = app.bundleID {
                        excludeApp(AppExclusion(bundleID: id, name: app.name))
                    }
                }
                let recentApps = model.knownApps.filter { app in
                    settings.exclusion(for: app.bundleID) == nil
                }
                if !recentApps.isEmpty {
                    Menu("Add a recent app") {
                        ForEach(recentApps, id: \.bundleID) { app in
                            Button(app.name ?? app.bundleID ?? "") {
                                if let id = app.bundleID {
                                    excludeApp(AppExclusion(bundleID: id, name: app.name))
                                }
                            }
                        }
                    }
                    .fixedSize()
                }
            }
            .controlSize(.small)
            Button("Also in Apps, with each app's mode and output") { showApps() }
                .voxLink()
        } footer: {
            Text("Matched on the app the text goes to: the one in front when the hotkey was pressed, or for a dictation started from the menu bar, the last app you used before Vox. With Vox's own window in front, the hotkey goes into Vox and these rules don't apply. \"Exclude from Insights\" writes no stats row and never sends the transcript for analysis (including dictations recorded before the rule). \"Don't keep in session history\" keeps the transcript out of sessions.json.")
        }
    }

    // MARK: Recordings

    private var recordingCount: String {
        let count = model.recordingUsage.count
        return "\(count) recording\(count == 1 ? "" : "s")"
    }

    private var recordings: some View {
        SettingsCard("Recordings") {
            LabeledContent {
                Picker("Keep recordings", selection: keepRecordingsBinding) {
                    ForEach(retentionChoices, id: \.self) { retention in
                        Text(retention.label).tag(retention)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(model.configUnreadable)
            } label: {
                RowLabel(
                    title: "Keep recordings",
                    detail: "Saves each dictation's audio on this Mac, so you can play it back or re-transcribe it with another model from History. Compressed (AAC), about 3 KB per second of speech."
                )
            }
            if model.configUnreadable {
                Label("Vox can't read config.json, so this shows Off rather than your setting. Until the file is fixed, nothing new is recorded and nothing is deleted.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(VoxTheme.warningText)
            } else if model.keepRecordings == .notSet {
                Label("Not set: an older version of Vox may have removed this setting. The \(recordingCount) below are kept and don't expire, and nothing new is recorded. Pick a period, or Off to delete them.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(VoxTheme.warningText)
            } else if !model.keepRecordings.isKnown {
                Label("Set by a newer version of Vox. This version doesn't record and deletes nothing until you pick a period.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(VoxTheme.secondaryText)
            }
            if model.keepRecordings.isOn, !model.keepsHistory {
                Label("Session history is off, so no audio is kept: each recording is filed under its history entry.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(VoxTheme.warningText)
            }
            LabeledContent {
                HStack {
                    Text(usageLine).foregroundStyle(VoxTheme.secondaryText).monospacedDigit()
                    Button("Delete all recordings…", role: .destructive) {
                        DestructiveAlert.confirm(.deleteRecordings(count: model.recordingUsage.count, bytes: model.recordingUsage.bytes)) {
                            model.deleteAllRecordings()
                        }
                    }
                        .voxButton(.destructive, size: .small)
                        .fixedSize()
                        .disabled(model.recordingUsage.count == 0)
                }
            } label: {
                RowLabel(title: "Kept recordings", detail: "A recording never outlives its session history entry.")
            }
            if model.flaggedClipUsage.count > 0 || !model.issues.isEmpty {
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 6) {
                        Text(flaggedClipsLine).foregroundStyle(VoxTheme.secondaryText).monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                        HStack {
                            Button("Show in Finder") { model.revealIssuesFolder() }
                                .voxButton(.secondary, size: .small)
                                .fixedSize()
                            Button("Delete flagged clips…", role: .destructive) {
                                DestructiveAlert.confirm(.deleteFlaggedClips(count: model.flaggedClipUsage.count, bytes: model.flaggedClipUsage.bytes)) {
                                    model.deleteFlaggedClips()
                                }
                            }
                                .voxButton(.destructive, size: .small)
                                .fixedSize()
                                .disabled(model.flaggedClipUsage.count == 0)
                        }
                    }
                } label: {
                    RowLabel(
                        title: "Flagged clips",
                        detail: "When you flag a dictation as wrong in History, its recording is copied and kept until you unflag it, even after the period above. Deleting all recordings, turning recordings off, or clearing session history deletes them too."
                    )
                }
            }
        } footer: {
            Text(recordingsFooter)
        }
    }

    /// Plus "Not set" or a value a newer Vox wrote, so the picker can show it.
    private var retentionChoices: [RecordingRetention] {
        RecordingRetention.allCases + (model.keepRecordings.isKnown ? [] : [model.keepRecordings])
    }

    private var usageLine: String {
        let usage = model.recordingUsage
        guard usage.count > 0 else { return "None" }
        return "\(recordingCount) · \(ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file))"
    }

    private var flaggedClipsLine: String {
        let usage = model.flaggedClipUsage
        let flags = model.issues.count
        let flagged = "\(flags) flagged"
        guard usage.count > 0 else { return flagged + " · no clips" }
        return "\(flagged) · \(usage.count) clip\(usage.count == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file))"
    }

    private var recordingsFooter: String {
        var parts = [
            "Off by default. Stored only in Vox's recordings folder on this Mac (owner-only, kept out of Time Machine) and never sent anywhere.",
            "Deleting a session from history deletes its recording, and apps set to \"Don't keep in session history\" never keep audio.",
        ]
        if let limit = model.historyLimit {
            parts.append("Session history keeps your last \(limit) dictations, so older recordings go with them.")
        }
        parts.append("Expired recordings are removed when Vox starts and once a day.")
        return parts.joined(separator: " ")
    }

    private var keepRecordingsBinding: Binding<RecordingRetention> {
        Binding(
            get: { model.keepRecordings },
            set: { newValue in
                if newValue == .off, model.recordingUsage.count > 0 {
                    DestructiveAlert.confirm(.stopKeepingRecordings(count: model.recordingUsage.count, bytes: model.recordingUsage.bytes)) {
                        model.setKeepRecordings(.off)
                    }
                } else {
                    model.setKeepRecordings(newValue)
                }
            }
        )
    }

    // MARK: Retention

    private var retention: some View {
        SettingsCard("Retention") {
            LabeledContent {
                Picker("Keep Insights data for", selection: retentionBinding) {
                    Text("Forever").tag(0)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("1 year").tag(365)
                }
                .labelsHidden()
                .fixedSize()
            } label: {
                RowLabel(
                    title: "Keep Insights data for",
                    detail: "Stats rows carry no transcript text. LLM topics and summaries do describe what you said: they stay, even after the transcript leaves session history, until this period ends or you delete them. Session history has its own limit."
                )
            }
        }
    }

    private func excludeApp(_ exclusion: AppExclusion) {
        model.setExclusion(exclusion)
        if exclusion.excludeFromInsights == true, model.knownApps.contains(where: {
            $0.bundleID?.caseInsensitiveCompare(exclusion.bundleID) == .orderedSame
        }) {
            confirmForget(exclusion)
        }
    }

    private func confirmForget(_ exclusion: AppExclusion) {
        DestructiveAlert.confirm(.forgetApp(exclusion.name ?? exclusion.bundleID)) {
            model.forgetApp(bundleID: exclusion.bundleID)
        }
    }

    // MARK: Bindings

    private func binding(_ keyPath: WritableKeyPath<InsightsConfig, Bool?>, default value: Bool) -> Binding<Bool> {
        Binding(
            get: { model.settings[keyPath: keyPath] ?? value },
            set: { newValue in model.updateSettings { $0[keyPath: keyPath] = newValue } }
        )
    }

    private var scheduleBinding: Binding<InsightsConfig.Schedule> {
        Binding(
            get: { model.settings.schedule },
            set: { newValue in model.updateSettings { $0.llmSchedule = newValue } }
        )
    }

    private var retentionBinding: Binding<Int> {
        Binding(
            get: { model.settings.retentionDays ?? 0 },
            set: { newValue in model.updateSettings { $0.retentionDays = newValue == 0 ? nil : newValue } }
        )
    }

    private var historyBinding: Binding<Bool> {
        Binding(
            get: { state.config.output.keepSessionHistory },
            set: { newValue in model.updateConfig { $0.output.keepSessionHistory = newValue } }
        )
    }

    private var sessionHistoryLimitBinding: Binding<Int> {
        Binding(
            get: { state.config.output.sessionHistoryLimit ?? 50 },
            set: { newValue in setHistoryLimit(newValue) }
        )
    }

    private var sessionHistoryUnlimitedBinding: Binding<Bool> {
        Binding(
            get: { state.config.output.sessionHistoryLimit == nil },
            set: { unlimited in setHistoryLimit(unlimited ? nil : 50) }
        )
    }

    /// A limit below what history holds deletes the oldest entries at the
    /// next dictation: confirmed first, with the count.
    private func setHistoryLimit(_ limit: Int?) {
        let apply: () -> Void = { _ = model.updateConfig { $0.output.sessionHistoryLimit = limit } }
        if let limit, state.history.count > limit {
            DestructiveAlert.confirm(.trimHistory(limit: limit, entries: state.history.count), onConfirm: apply)
        } else {
            apply()
        }
    }
}

private struct ExclusionRow: View {
    let exclusion: AppExclusion
    @ObservedObject var model: InsightsModel
    /// Called when "Exclude from Insights" is switched on.
    let onExcluded: (AppExclusion) -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(exclusion.name ?? exclusion.bundleID)
                Text(exclusion.bundleID).font(.caption).foregroundStyle(VoxTheme.secondaryText)
            }
            Spacer()
            Toggle("Exclude from Insights", isOn: Binding(
                get: { exclusion.excludeFromInsights == true },
                set: { newValue in
                    var updated = exclusion
                    updated.excludeFromInsights = newValue
                    model.setExclusion(updated)
                    if newValue { onExcluded(updated) }
                }
            ))
            Toggle("Don't keep in session history", isOn: Binding(
                get: { exclusion.skipSessionHistory == true },
                set: { newValue in
                    var updated = exclusion
                    updated.skipSessionHistory = newValue
                    model.setExclusion(updated)
                }
            ))
            Button {
                model.removeExclusion(bundleID: exclusion.bundleID)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(VoxIconButtonStyle())
            .accessibilityLabel("Remove rule")
            .help("Remove this rule")
        }
        .toggleStyle(.checkbox)
    }
}

/// Typing-speed setting plus a quick test: a fixed sentence, a timer that
/// starts on the first keystroke, and a WPM result (standard 5 characters per
/// word, counting only correctly typed characters).
struct TypingSpeedSheet: View {
    @ObservedObject var model: InsightsModel
    @Binding var isPresented: Bool

    static let sample = "The quick brown fox jumps over the lazy dog while the five boxing wizards jump quickly."

    @State private var typed = ""
    @State private var startedAt: Date?
    @State private var result: Int?
    @State private var manualWPM = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Typing speed").font(.title3.bold())
            Text("Your speaking WPM is compared with \(model.settings.usesOwnTypingWPM ? "your typing speed" : "an average typing speed of \(InsightsConfig.averageTypingWPM) WPM"). Enter your own, or take a quick test.")
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                VoxTextField("Your typing WPM", text: $manualWPM)
                    .voxField()
                    .frame(width: 140)
                Button("Save") {
                    if let value = Int(manualWPM.trimmingCharacters(in: .whitespaces)), (1...300).contains(value) {
                        model.updateSettings { $0.typingWPM = value }
                    }
                }
                Button("Use the average (\(InsightsConfig.averageTypingWPM))") {
                    manualWPM = ""
                    model.updateSettings { $0.typingWPM = nil }
                }
            }

            Divider()

            Text("Quick test: type this sentence.").font(.headline)
            Text(Self.sample)
                .font(.system(.body, design: .monospaced))
                .textSelection(.disabled)
            VoxTextField("Start typing…", text: $typed)
                .voxField(font: .system(.body, design: .monospaced))
                .disabled(result != nil)
                .onChange(of: typed) { value in
                    if startedAt == nil, !value.isEmpty { startedAt = Date() }
                    if value.count >= Self.sample.count { finish() }
                }
                .onSubmit(finish)
            HStack {
                if let result {
                    Text("\(result) WPM").font(.title2.bold()).monospacedDigit()
                    Button("Use this") {
                        manualWPM = "\(result)"
                        model.updateSettings { $0.typingWPM = result }
                    }
                }
                Spacer()
                Button("Restart") {
                    typed = ""
                    startedAt = nil
                    result = nil
                }
                Button("Done") { isPresented = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { manualWPM = model.settings.typingWPM.map(String.init) ?? "" }
    }

    private func finish() {
        guard result == nil, let startedAt, !typed.isEmpty else { return }
        let minutes = Date().timeIntervalSince(startedAt) / 60
        guard minutes > 0 else { return }
        let correct = zip(typed, Self.sample).filter { $0 == $1 }.count
        result = max(1, Int((Double(correct) / 5 / minutes).rounded()))
    }
}
