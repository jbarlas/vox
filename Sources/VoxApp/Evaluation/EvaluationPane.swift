import Charts
import SwiftUI
import VoxKit

/// Vox window › Evaluation: how each mode's candidates (model × prompt
/// version) score against your ideal outputs, what the engine recommends,
/// blind A/B, and when it runs. It never changes a mode's model or prompt;
/// "Open Modes" is how you act on a recommendation.
struct EvaluationPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var model: EvaluationModel
    @ObservedObject var scheduler: EvaluationScheduler
    var show: (VoxSection) -> Void = { _ in }
    @State private var error: String?

    private var snapshot: EvaluationModel.Snapshot { model.snapshot }

    var body: some View {
        VoxPane(
            title: "Evaluation",
            subtitle: "Compares models and prompt versions with the ideal outputs you saved in History. It runs only on this Mac and never changes your settings."
        ) {
            if snapshot.cases.isEmpty, model.loaded {
                emptyState
            } else {
                recommendations
                candidatesCard
                if snapshot.runs.count >= 2 { trendCard }
                BlindCompareCard(model: model)
                corpusCard
            }
            scheduleCard
        }
        .onAppear { model.reload() }
    }

    // MARK: Empty

    private var emptyState: some View {
        SettingsCard("Get started") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Save a few ideal outputs first")
                    .font(.system(size: 13, weight: .semibold))
                Text("In History, expand a Smooth dictation and choose Mark as Ideal if it came out right, or Edit as Ideal… to write what it should have said. Vox compares models and prompts against those, while you're away.")
                    .font(.system(size: 12.5)).foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open History") { show(.history) }.voxButton(.primary)
            }
        }
    }

    // MARK: Recommendations

    private var recommendations: some View {
        ForEach(snapshot.recommendations, id: \.mode) { recommendation in
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon(recommendation.kind))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(VoxTheme.accentText)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 4) {
                    Text(heading(recommendation.kind)).font(.system(size: 13, weight: .semibold))
                    Text(recommendation.message)
                        .font(.system(size: 12.5)).foregroundStyle(VoxTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if recommendation.kind == .switchModel || recommendation.kind == .reprompt {
                    Button("Open Modes") { show(.modes) }.voxButton(size: .small)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .voxCard()
        }
    }

    private func icon(_ kind: EvalRecommendation.Kind) -> String {
        switch kind {
        case .keep: return "checkmark.seal"
        case .reprompt: return "text.bubble"
        case .switchModel: return "arrow.triangle.swap"
        case .needsData: return "tray.and.arrow.down"
        }
    }

    private func heading(_ kind: EvalRecommendation.Kind) -> String {
        switch kind {
        case .keep: return "Keep what you have"
        case .reprompt: return "A prompt version does better"
        case .switchModel: return "Another model does better"
        case .needsData: return "Not enough to say yet"
        }
    }

    // MARK: Candidates

    private var candidatesCard: some View {
        SettingsCard("Candidates") {
            VStack(alignment: .leading, spacing: 10) {
                row {
                    header("Model")
                } scored: { header("Scored") } match: { header("Match") } errors: { header("Errors/10") } typical: { header("Typical") } picks: { header("Picks") }
                ForEach(snapshot.summaries, id: \.candidate.key) { summary in
                    Divider()
                    row {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(summary.candidate.model).font(.system(size: 13, weight: .medium))
                                .foregroundStyle(summary.candidate.isLive ? VoxTheme.accentText : Color.primary)
                                .lineLimit(1).truncationMode(.middle)
                            Text((summary.candidate.isLive ? "In use · " : "") + summary.candidate.promptLabel)
                                .font(.system(size: 11.5)).foregroundStyle(VoxTheme.secondaryText).lineLimit(1)
                        }
                    } scored: {
                        Text("\(summary.scored)/\(summary.cases)").monospacedDigit()
                            .foregroundStyle(summary.complete ? Color.primary : VoxTheme.secondaryText)
                    } match: {
                        matchBar(summary.meanSimilarity)
                    } errors: {
                        Text(summary.errorsPer10.map { String(format: "%.1f", $0) } ?? "—").monospacedDigit()
                    } typical: {
                        Text(latency(summary)).monospacedDigit().foregroundStyle(VoxTheme.secondaryText)
                    } picks: {
                        Text(picks(summary.candidate.key)).monospacedDigit().foregroundStyle(VoxTheme.secondaryText)
                    }
                    .font(.system(size: 12.5))
                }
            }
            if let live = snapshot.summaries.first(where: \.candidate.isLive), live.scenarios.count > 1 {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("By scenario, as in use").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(VoxTheme.secondaryText)
                    ForEach(live.scenarios, id: \.name) { scenario in
                        HStack {
                            Text(scenarioTitle(scenario.name)).font(.system(size: 12.5))
                            Spacer()
                            Text("\(scenario.meanSimilarity.map { "\(Int(($0 * 100).rounded()))%" } ?? "—") match · \(scenario.errors) error\(scenario.errors == 1 ? "" : "s") in \(scenario.scored)")
                                .font(.system(size: 12)).monospacedDigit().foregroundStyle(VoxTheme.secondaryText)
                        }
                    }
                }
            }
        } footer: {
            Text("Match is how close each output is to your ideal, word by word (numbers count the same written either way). Errors are rule checks: a dropped phrase, a correction left in, a lost name, number or path, a misspelled vocabulary term, or an output the mode's guard would reject.")
        }
    }

    /// "smooth · Slack" → "Smooth in Slack".
    private func scenarioTitle(_ name: String) -> String {
        let parts = name.components(separatedBy: " · ")
        let mode = InsightsFormatName.mode(parts.first ?? name)
        return parts.count > 1 ? "\(mode) in \(parts.dropFirst().joined(separator: " · "))" : mode
    }

    private var trendDomain: ClosedRange<Double> {
        let values = snapshot.runs.compactMap(\.meanSimilarity).map { $0 * 100 }
        let low = max(0, ((values.min() ?? 0) - 5).rounded(.down))
        return low...100
    }

    /// One table row: a flexible name column, then fixed numeric ones, so a
    /// narrow window truncates the name rather than overflowing.
    private func row<N: View, A: View, B: View, C: View, D: View, E: View>(
        @ViewBuilder _ name: () -> N, @ViewBuilder scored: () -> A, @ViewBuilder match: () -> B,
        @ViewBuilder errors: () -> C, @ViewBuilder typical: () -> D, @ViewBuilder picks: () -> E
    ) -> some View {
        HStack(spacing: 10) {
            name().frame(maxWidth: .infinity, alignment: .leading)
            scored().frame(width: 44, alignment: .leading)
            match().frame(width: 92, alignment: .leading)
            errors().frame(width: 62, alignment: .leading)
            typical().frame(width: 52, alignment: .leading)
            picks().frame(width: 66, alignment: .leading)
        }
    }

    private func header(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(VoxTheme.secondaryText).lineLimit(1)
    }

    private func matchBar(_ value: Double?) -> some View {
        HStack(spacing: 6) {
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08)).frame(width: 44, height: 6)
                Capsule().fill(VoxTheme.accent).frame(width: 44 * CGFloat(value ?? 0), height: 6)
            }
            Text(value.map { "\(Int(($0 * 100).rounded()))%" } ?? "—").monospacedDigit()
                .lineLimit(1).fixedSize()
                .frame(minWidth: 38, alignment: .leading)
        }
    }

    private func latency(_ summary: EvalSummary) -> String {
        guard let p50 = summary.p50LatencyMs else { return "—" }
        return ModeEval.seconds(p50)
    }

    private func picks(_ key: String) -> String {
        guard let standing = snapshot.standings.first(where: { $0.key == key }), standing.picks > 0 else { return "—" }
        return "\(Int((standing.winRate * 100).rounded()))% of \(standing.picks)"
    }

    // MARK: Trend

    private var trendCard: some View {
        SettingsCard("Match over time") {
            Chart {
                ForEach(Array(snapshot.runs.enumerated()), id: \.offset) { _, run in
                    if let similarity = run.meanSimilarity {
                        LineMark(
                            x: .value("Run", run.at), y: .value("Match", similarity * 100),
                            series: .value("Candidate", "\(run.model) · \(run.promptLabel)")
                        )
                        .foregroundStyle(by: .value("Candidate", "\(run.model) · \(run.promptLabel)")) // contrast-ok: chart series key, not a colour
                        .interpolationMethod(.monotone)
                        PointMark(x: .value("Run", run.at), y: .value("Match", similarity * 100))
                            .foregroundStyle(by: .value("Candidate", "\(run.model) · \(run.promptLabel)")) // contrast-ok: chart series key, not a colour
                            .symbolSize(16)
                    }
                }
            }
            .chartForegroundStyleScale(range: [VoxTheme.accent, VoxTheme.warningTint, Color.primary])
            .chartYScale(domain: trendDomain)
            .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) { AxisGridLine(); AxisValueLabel() } }
            .chartLegend(position: .bottom, alignment: .leading)
            .frame(height: 150)
        } footer: {
            Text("Each point is one run's average over the ideals it scored. Ideals change over time, so compare candidates on the same day rather than across months.")
        }
    }

    // MARK: Corpus

    private var corpusCard: some View {
        SettingsCard("Ideal outputs") {
            LabeledContent {
                Button("Add in History") { show(.history) }
            } label: {
                let modes = Dictionary(grouping: snapshot.cases, by: \.mode)
                    .map { "\(InsightsFormatName.mode($0.key)) \($0.value.count)" }.sorted().joined(separator: " · ")
                RowLabel(
                    title: "\(snapshot.cases.count) ideal\(snapshot.cases.count == 1 ? "" : "s")",
                    detail: "\(modes). Corpus \(snapshot.corpusVersion). More ideals, in more apps, make the comparison fairer."
                )
            }
            LabeledContent {
                Button("Delete…", role: .destructive) {
                    DestructiveAlert.confirm(.deleteEvalResults(count: snapshot.outputs.count)) {
                        do {
                            try EvalResultsStore(paths: model.paths).removeAll()
                            model.resultsDeleted()
                        } catch let failure {
                            error = "Couldn't delete the results: \(failure.localizedDescription)"
                        }
                    }
                }
                .voxButton(.destructive, size: .small)
                // A batch still running would drop its writes anyway; this
                // just keeps Delete from looking like it raced one.
                .disabled(snapshot.outputs.isEmpty || scheduler.isRunning)
                .help(scheduler.isRunning ? "Wait for the run to finish." : "")
            } label: {
                RowLabel(
                    title: "Results: \(snapshot.outputs.count) scored output\(snapshot.outputs.count == 1 ? "" : "s")",
                    detail: "Kept on this Mac and deleted when you clear history. Ideals and your picks are kept."
                )
            }
            if let error { Text(error).font(.caption).foregroundStyle(VoxTheme.destructiveText) }
            if !snapshot.problems.isEmpty {
                Text(snapshot.problems.joined(separator: " · ")).font(.caption).foregroundStyle(VoxTheme.warningText)
            }
        }
    }

    // MARK: Schedule

    private var schedule: Binding<EvaluationConfig.Schedule> {
        Binding(
            get: { state.config.evaluation?.effectiveSchedule ?? .whileAway },
            set: { value in
                error = state.save { config in
                    var evaluation = config.evaluation ?? EvaluationConfig()
                    evaluation.schedule = value
                    config.evaluation = evaluation
                }
                scheduler.update()
            }
        )
    }

    private var scheduleCard: some View {
        SettingsCard("When it runs") {
            LabeledContent {
                Picker("", selection: schedule) {
                    Text("While I'm away").tag(EvaluationConfig.Schedule.whileAway)
                    Text("Only when I ask").tag(EvaluationConfig.Schedule.manual)
                    Text("Off").tag(EvaluationConfig.Schedule.off)
                }
                .labelsHidden()
                .fixedSize()
            } label: {
                RowLabel(
                    title: "Schedule",
                    detail: "While you're away means the screen is locked, or there's been no input for 20 minutes, with the Mac on power. A run stops when you come back or start dictating."
                )
            }
            LabeledContent {
                Button(scheduler.isRunning ? "Running…" : "Run Now") { Task { await scheduler.runNow() } }
                    .disabled(scheduler.isRunning || snapshot.cases.isEmpty)
            } label: {
                RowLabel(title: "Status", detail: scheduler.statusLine)
            }
        } footer: {
            Text("Run Now only uses models Ollama already has loaded, so the one you dictate with is never unloaded while you're here. Comparing another model waits until you're away; Vox then loads your dictation model back. Endpoints that aren't on this Mac are never used.")
        }
    }
}
