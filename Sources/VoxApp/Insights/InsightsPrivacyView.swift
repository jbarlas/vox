import SwiftUI
import VoxKit

/// Insights › Privacy & data. Takes only an `InsightsModel`.
struct InsightsPrivacyView: View {
    @ObservedObject var model: InsightsModel
    let onBack: () -> Void

    @State private var overrideBaseURL = ""
    @State private var overrideModel = ""
    @State private var overrideKeyVar = ""
    @State private var overrideError: String?
    @State private var confirmingDeleteAll = false
    @State private var confirmingDeleteSummaries = false
    /// Set when an app was just excluded from Insights, to offer deleting
    /// what was already recorded for it.
    @State private var forgetCandidate: AppExclusion?
    @State private var showingCategories = false
    @State private var confirmingDeleteRecordings = false
    @State private var confirmingRecordingsOff = false

    private var settings: InsightsConfig { model.settings }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Insights › Privacy & data").font(.title2.bold())
                Spacer()
                Button("Back to dashboard", action: onBack)
            }
            Form {
                collection
                analysis
                exclusions
                recordings
                retention
            }
            .formStyle(.grouped)
        }
        .onAppear(perform: loadOverrideFields)
        .sheet(isPresented: $showingCategories) {
            CategoriesSheet(model: model, isPresented: $showingCategories)
        }
        .confirmationDialog(
            "Delete all Insights data?",
            isPresented: $confirmingDeleteAll
        ) {
            Button("Delete Insights data", role: .destructive) { model.deleteAll() }
        } message: {
            Text("Removes insights.jsonl and insights-analysis.jsonl (stats, categories, topics and summaries). Session history is not touched; clear it separately from the menu bar.")
        }
        .confirmationDialog(
            "Also delete existing Insights data for \(forgetCandidate?.name ?? forgetCandidate?.bundleID ?? "this app")?",
            isPresented: Binding(get: { forgetCandidate != nil }, set: { if !$0 { forgetCandidate = nil } }),
            presenting: forgetCandidate
        ) { exclusion in
            Button("Delete existing data", role: .destructive) { model.forgetApp(bundleID: exclusion.bundleID) }
            Button("Keep it", role: .cancel) {}
        } message: { _ in
            Text("New dictations in this app are no longer recorded, and existing ones are never sent for analysis. Their stats, topics and summaries stay until you delete them here.")
        }
        .confirmationDialog("Delete all recordings?", isPresented: $confirmingDeleteRecordings) {
            Button("Delete \(recordingCount)", role: .destructive) { model.deleteAllRecordings() }
        } message: {
            Text("Removes the audio of every kept dictation from this Mac. Session history, its text and Insights are not touched. This can't be undone.")
        }
        .confirmationDialog("Stop keeping recordings?", isPresented: $confirmingRecordingsOff) {
            Button("Turn off and delete \(recordingCount)", role: .destructive) { model.setKeepRecordings(.off) }
        } message: {
            Text("The audio already kept is deleted too. Session history and its text stay.")
        }
        .confirmationDialog("Delete all topics and summaries?", isPresented: $confirmingDeleteSummaries) {
            Button("Delete summaries", role: .destructive) { model.deleteSummaries() }
        } message: {
            Text("Keeps the usage stats. Sessions still in history can be analyzed again.")
        }
    }

    // MARK: Collection

    private var collection: some View {
        Section("Collection") {
            Toggle(isOn: binding(\.enabled, default: true)) {
                Text("Collect usage stats")
                Text("App, word count, speaking time and filler count per dictation. No audio and no transcript text.")
            }
            Toggle(isOn: binding(\.recordApp, default: true)) {
                Text("Record the frontmost app")
                Text("Bundle ID and name of the app in front when you pressed the hotkey. Popover dictations record no app.")
            }
            .disabled(!settings.isEnabled)
        }
    }

    // MARK: LLM analysis

    private var analysis: some View {
        Section("LLM analysis") {
            Toggle(isOn: binding(\.llmAnalysis, default: false)) {
                Text("Analyze transcripts with an LLM")
                Text("Puts each dictation in a category from your list, with a short specific topic and a one-line summary. These are what Top categories, the Recent sessions list and search show.")
            }
            LabeledContent("Categories") {
                HStack {
                    Text(settings.categoryList.joined(separator: ", "))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                    Button("Edit…") { showingCategories = true }
                }
            }
            destinationNote
            LabeledContent("Endpoint override") {
                VStack(alignment: .trailing, spacing: 4) {
                    TextField("Base URL (default: the modes' endpoint)", text: $overrideBaseURL)
                    TextField("Model (default: \(model.analysisLLM.model))", text: $overrideModel)
                    TextField("API key env var (default: none for a new URL)", text: $overrideKeyVar)
                    HStack {
                        if let overrideError {
                            Text(overrideError).font(.caption).foregroundStyle(.red)
                        }
                        Button("Reset") {
                            overrideBaseURL = ""
                            overrideModel = ""
                            overrideKeyVar = ""
                            applyOverride()
                        }
                        Button("Apply", action: applyOverride)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 360)
            }
            Picker("When to run", selection: scheduleBinding) {
                Text("When idle").tag(InsightsConfig.Schedule.idle)
                Text("After each dictation").tag(InsightsConfig.Schedule.afterEach)
                Text("Only on demand").tag(InsightsConfig.Schedule.manual)
            }
            .pickerStyle(.segmented)
            LabeledContent("Status") {
                HStack {
                    Text(statusLine).foregroundStyle(.secondary)
                    if model.isAnalyzing {
                        Button("Stop") { model.cancelAnalysis() }
                    } else {
                        Button("Analyze now") { model.analyzeNow() }
                    }
                }
            }
            if let message = model.statusMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            Button("Delete all topics and summaries…") { confirmingDeleteSummaries = true }
        }
    }

    /// Says plainly where transcript text goes.
    @ViewBuilder
    private var destinationNote: some View {
        let llm = model.analysisLLM
        if model.analysisIsRemote {
            Label(
                "Transcript text is sent to \(llm.endpointHost) (\(llm.model)) for analysis. That host is not on this Mac.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
            .font(.callout)
        } else {
            Label("Runs on this Mac: \(llm.baseURL) · \(llm.model)", systemImage: "lock.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var statusLine: String {
        if case .running(let done, let total) = model.activity {
            return "Analyzing \(done)/\(total)…"
        }
        let status = model.report.analysis
        return "\(status.analyzed) analyzed · \(status.pending) pending · \(status.failed) failed"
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
        Section {
            if settings.exclusions.isEmpty {
                Text("No app rules.").foregroundStyle(.secondary)
            }
            ForEach(settings.exclusions) { exclusion in
                ExclusionRow(exclusion: exclusion, model: model, onExcluded: { forgetCandidate = $0 })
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
        } header: {
            Text("Per-app rules")
        } footer: {
            Text("Matched on the app in front when the hotkey was pressed. Dictations started from the menu bar popover have no app, so these rules don't apply to them. \"Exclude from Insights\" writes no stats row and never sends the transcript for analysis (including dictations recorded before the rule). \"Don't keep in session history\" keeps the transcript out of sessions.json.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Recordings

    private var recordingCount: String {
        let count = model.recordingUsage.count
        return "\(count) recording\(count == 1 ? "" : "s")"
    }

    private var recordings: some View {
        Section {
            Picker(selection: keepRecordingsBinding) {
                ForEach(retentionChoices, id: \.self) { retention in
                    Text(retention.label).tag(retention)
                }
            } label: {
                Text("Keep recordings")
                Text("Saves each dictation's audio on this Mac, so you can play it back or re-transcribe it with another model from Recent sessions. Compressed (AAC), about 3 KB per second of speech.")
            }
            if !model.keepRecordings.isKnown {
                Label("Set by a newer version of Vox. This version doesn't record and deletes nothing until you pick a period.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if model.keepRecordings.isOn, !model.keepsHistory {
                Label("Session history is off, so no audio is kept: each recording is filed under its history entry.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            LabeledContent {
                HStack {
                    Text(usageLine).foregroundStyle(.secondary).monospacedDigit()
                    Button("Delete all recordings…", role: .destructive) { confirmingDeleteRecordings = true }
                        .disabled(model.recordingUsage.count == 0)
                }
            } label: {
                Text("Kept recordings")
                Text("A recording never outlives its session history entry.")
            }
        } header: {
            Text("Recordings")
        } footer: {
            Text(recordingsFooter)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Plus a value a newer Vox wrote, so the picker can show it.
    private var retentionChoices: [RecordingRetention] {
        RecordingRetention.allCases + (model.keepRecordings.isKnown ? [] : [model.keepRecordings])
    }

    private var usageLine: String {
        let usage = model.recordingUsage
        guard usage.count > 0 else { return "None" }
        return "\(recordingCount) · \(ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file))"
    }

    private var recordingsFooter: String {
        var parts = [
            "Off by default. Stored only in Vox's recordings folder on this Mac and never sent anywhere.",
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
                    confirmingRecordingsOff = true
                } else {
                    model.setKeepRecordings(newValue)
                }
            }
        )
    }

    // MARK: Retention

    private var retention: some View {
        Section("Retention") {
            Picker(selection: retentionBinding) {
                Text("Forever").tag(0)
                Text("30 days").tag(30)
                Text("90 days").tag(90)
                Text("1 year").tag(365)
            } label: {
                Text("Keep Insights data for")
                Text("Stats rows carry no transcript text. LLM topics and summaries do describe what you said: they stay, even after the transcript leaves session history, until this period ends or you delete them. Session history has its own limit.")
            }
            LabeledContent {
                Button("Delete all…", role: .destructive) { confirmingDeleteAll = true }
            } label: {
                Text("Delete Insights data")
                Text("Removes insights.jsonl and insights-analysis.jsonl. Session history is cleared separately from the menu bar.")
            }
        }
    }

    private func excludeApp(_ exclusion: AppExclusion) {
        model.setExclusion(exclusion)
        if exclusion.excludeFromInsights == true, model.knownApps.contains(where: {
            $0.bundleID?.caseInsensitiveCompare(exclusion.bundleID) == .orderedSame
        }) {
            forgetCandidate = exclusion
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
                Text(exclusion.bundleID).font(.caption).foregroundStyle(.secondary)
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
            .buttonStyle(.borderless)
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
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                TextField("Your typing WPM", text: $manualWPM)
                    .textFieldStyle(.roundedBorder)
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
            TextField("Start typing…", text: $typed)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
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
