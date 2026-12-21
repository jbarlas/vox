import Charts
import SwiftUI
import VoxKit

/// Settings → Insights. Self-contained: takes only an `InsightsModel`, so it
/// can be hosted in a standalone window later without changes.
struct InsightsPane: View {
    @ObservedObject var model: InsightsModel
    @State private var showingPrivacy = false

    var body: some View {
        if showingPrivacy {
            InsightsPrivacyView(model: model, onBack: { showingPrivacy = false })
        } else {
            InsightsDashboard(model: model, onPrivacy: { showingPrivacy = true })
        }
    }
}

struct InsightsDashboard: View {
    @ObservedObject var model: InsightsModel
    let onPrivacy: () -> Void
    @State private var showingTypingSheet = false

    private var report: InsightsReport { model.report }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if !model.settings.isEnabled {
                    InsightsCard {
                        Text("Usage stats are off. Turn them on in Privacy & data.")
                            .foregroundStyle(.secondary)
                    }
                }
                statCards
                HStack(alignment: .top, spacing: 14) {
                    wpmChart.frame(maxWidth: .infinity)
                    appsCard.frame(width: 240)
                }
                HStack(alignment: .top, spacing: 14) {
                    topicsCard.frame(width: 240)
                    recentCard.frame(maxWidth: .infinity)
                }
                footer
            }
            .padding(.bottom, 8)
        }
        .sheet(isPresented: $showingTypingSheet) {
            TypingSpeedSheet(model: model, isPresented: $showingTypingSheet)
        }
    }

    private var header: some View {
        HStack {
            Text("Insights").font(.title2.bold())
            Spacer()
            Picker("Range", selection: $model.range) {
                ForEach([InsightsRange.today, .week, .month, .all]) { range in
                    Text(range.title).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 300)
        }
    }

    // MARK: Stat cards

    private var statCards: some View {
        HStack(spacing: 14) {
            StatCard(
                title: "Words dictated",
                value: InsightsFormat.number(report.totals.words),
                unit: nil,
                caption: wordsCaption
            )
            StatCard(
                title: "Average speed",
                value: report.totals.avgWpm.map { InsightsFormat.number(Int($0.rounded())) } ?? "–",
                unit: "WPM",
                caption: typingCaption,
                action: ("Typing speed…", { showingTypingSheet = true })
            )
            StatCard(
                title: "Filler words",
                value: InsightsFormat.number(report.totals.fillers),
                unit: nil,
                caption: fillerCaption
            )
            StatCard(
                title: "Streak",
                value: "\(report.streak.current)",
                unit: report.streak.current == 1 ? "day" : "days",
                caption: "Best: \(report.streak.best) \(report.streak.best == 1 ? "day" : "days")"
            )
        }
    }

    private var wordsCaption: String {
        var caption = "\(InsightsFormat.number(report.totals.sessions)) sessions"
        if let previous = report.previousTotals, previous.words > 0 {
            let change = Double(report.totals.words - previous.words) / Double(previous.words) * 100
            caption += String(format: " · %@%.0f%% vs previous", change >= 0 ? "▲ " : "▼ ", abs(change))
        }
        return caption
    }

    private var typingCaption: String {
        let typing = report.typing
        let label = typing.isAverage ? "average typing (\(typing.typingWpm) WPM)" : "your typing (\(typing.typingWpm) WPM)"
        guard let ratio = typing.ratio else { return "vs \(label)" }
        return String(format: "≈ %.1f× %@", ratio, label)
    }

    private var fillerCaption: String {
        guard report.totals.rawWords > 0 else { return "found in raw transcripts" }
        let share = Double(report.totals.fillers) / Double(report.totals.rawWords) * 100
        return String(format: "%.1f%% of raw words", share)
    }

    // MARK: Chart

    private var wpmChart: some View {
        InsightsCard {
            HStack {
                Text("Words per minute").font(.headline)
                Spacer()
                Text("last 30 days").font(.caption).foregroundStyle(.secondary)
            }
            let points = report.daily.compactMap { point -> (Date, Double)? in
                guard let wpm = point.wpm, let date = InsightsFormat.day(point.date) else { return nil }
                return (date, wpm)
            }
            if points.isEmpty {
                Text("No dictations long enough to measure yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                Chart {
                    ForEach(points, id: \.0) { point in
                        AreaMark(x: .value("Day", point.0, unit: .day), y: .value("WPM", point.1))
                            .foregroundStyle(Color.accentColor.opacity(0.12))
                        LineMark(x: .value("Day", point.0, unit: .day), y: .value("WPM", point.1))
                            .foregroundStyle(Color.accentColor)
                    }
                    if let average = report.allTime.avgWpm {
                        RuleMark(y: .value("Average", average))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .foregroundStyle(.secondary)
                            .annotation(position: .top, alignment: .trailing) {
                                Text("avg \(Int(average.rounded()))").font(.caption2).foregroundStyle(.secondary)
                            }
                    }
                }
                .frame(height: 170)
            }
        }
    }

    // MARK: Apps

    private var appsCard: some View {
        InsightsCard {
            HStack {
                Text("Where you dictate").font(.headline)
                Spacer()
                Text("sessions").font(.caption).foregroundStyle(.secondary)
            }
            if report.topApps.isEmpty {
                Text(model.settings.recordsApp ? "No app recorded yet. Popover dictations have no app." : "App recording is off.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(report.topApps) { app in
                ShareRow(label: app.name, fraction: app.share, trailing: InsightsFormat.percent(app.share))
            }
        }
    }

    // MARK: Topics

    private var topicsCard: some View {
        InsightsCard {
            HStack {
                Text("Top topics").font(.headline)
                Spacer()
                Text("LLM").font(.caption).foregroundStyle(.secondary)
            }
            if !model.settings.analysisEnabled && report.topTopics.isEmpty {
                Text("Topics come from the optional LLM analysis, which is off. Turn it on in Privacy & data.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            let maxCount = report.topTopics.map(\.sessions).max() ?? 1
            ForEach(report.topTopics) { topic in
                ShareRow(
                    label: topic.topic,
                    fraction: Double(topic.sessions) / Double(maxCount),
                    trailing: "\(topic.sessions)"
                )
            }
            Text(analysisLine).font(.caption).foregroundStyle(.secondary)
            if let accuracy = accuracyLine {
                Text(accuracy).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var analysisLine: String {
        let status = report.analysis
        var line = "\(status.analyzed) analyzed · \(status.pending) pending"
        if status.failed > 0 { line += " · \(status.failed) failed" }
        if model.settings.analysisEnabled { line += " · \(model.analysisLLM.model)" }
        return line
    }

    private var accuracyLine: String? {
        let status = report.analysis
        var parts: [String] = []
        if let accuracy = status.topicAccuracy {
            parts.append("topics \(status.topicCorrect)/\(status.topicMarked) (\(InsightsFormat.percent(accuracy)))")
        }
        if let accuracy = status.summaryAccuracy {
            parts.append("summaries \(status.summaryCorrect)/\(status.summaryMarked) (\(InsightsFormat.percent(accuracy)))")
        }
        return parts.isEmpty ? nil : "Spot-check: " + parts.joined(separator: ", ") + " marked correct"
    }

    // MARK: Recent sessions

    private var recentCard: some View {
        InsightsCard {
            HStack {
                Text("Recent sessions").font(.headline)
                Spacer()
                TextField("Search topics and summaries", text: $model.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                    .onChange(of: model.searchQuery) { _ in model.searchChanged() }
            }
            Text("Summaries are one-line LLM descriptions, so you can scan and search past dictations without storing the transcript here. Mark ✓/✗ to check how well the model does.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.recent.isEmpty {
                Text(model.searchQuery.isEmpty ? "No dictations in this range." : "No matches.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.recent.prefix(50)) { item in
                    RecentSessionRow(item: item, model: model)
                    Divider()
                }
            }
            HStack {
                if model.isAnalyzing {
                    ProgressView().controlSize(.small)
                    Button("Stop") { model.cancelAnalysis() }
                } else {
                    Button("Re-analyze listed") { model.reanalyzeListed() }
                        .help("Runs the LLM pass again over up to 25 of the sessions listed, so you can spot-check the results.")
                }
                Spacer()
            }
            .font(.caption)
        }
    }

    private var footer: some View {
        HStack {
            Label("Stored only on this Mac · no transcript text in stats", systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if let message = model.statusMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Button("Privacy & data…", action: onPrivacy).buttonStyle(.link)
            Button("Export JSON…") { model.exportJSON() }.buttonStyle(.link)
        }
    }
}

private struct RecentSessionRow: View {
    let item: InsightsSessionItem
    @ObservedObject var model: InsightsModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(InsightsFormat.time(item.row.startedAt)).monospacedDigit()
                Text(item.row.app?.name ?? sourceLabel).foregroundStyle(.secondary)
            }
            .frame(width: 110, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(item.row.words ?? 0) w").monospacedDigit()
                Text(item.wpm.map { "\(Int($0.rounded())) wpm" } ?? "–").foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(width: 64, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                analysisContent
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .padding(.vertical, 6)
    }

    private var sourceLabel: String {
        switch item.row.source {
        case .popover?: return "Popover"
        case .cli?: return "CLI"
        case .backfill?: return "Earlier"
        default: return "—"
        }
    }

    @ViewBuilder
    private var analysisContent: some View {
        switch item.analysis?.status {
        case .analyzed?:
            HStack(spacing: 6) {
                Text(item.analysis?.topic ?? "")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                VerdictButtons(verdict: item.analysis?.topicVerdict, label: "topic") { model.mark(item.id, topic: .some($0)) }
            }
            if let summary = item.analysis?.summary {
                HStack(alignment: .top, spacing: 6) {
                    Text(summary).fixedSize(horizontal: false, vertical: true)
                    VerdictButtons(verdict: item.analysis?.summaryVerdict, label: "summary") { model.mark(item.id, summary: .some($0)) }
                }
            }
        case .failed?:
            Text("Analysis failed: \(item.analysis?.error ?? "unknown")").font(.caption).foregroundStyle(.secondary)
        case .skipped?:
            Text("Not analyzed: transcript no longer in history").font(.caption).foregroundStyle(.secondary)
        case .retry?, nil:
            Text(model.settings.analysisEnabled ? "Not analyzed yet" : "").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// ✓ / ✗ marks for the spot-check eval. Clicking the active mark clears it.
private struct VerdictButtons: View {
    let verdict: Bool?
    let label: String
    let set: (Bool?) -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button { set(verdict == true ? nil : true) } label: {
                Image(systemName: verdict == true ? "checkmark.circle.fill" : "checkmark.circle")
                    .foregroundStyle(verdict == true ? Color.green : Color.secondary)
            }
            .help("Mark the \(label) correct")
            Button { set(verdict == false ? nil : false) } label: {
                Image(systemName: verdict == false ? "xmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(verdict == false ? Color.red : Color.secondary)
            }
            .help("Mark the \(label) wrong")
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Building blocks

struct InsightsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
    }
}

private struct StatCard: View {
    let title: String
    let value: String
    let unit: String?
    let caption: String
    var action: (String, () -> Void)?

    var body: some View {
        InsightsCard {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 26, weight: .semibold)).monospacedDigit()
                if let unit { Text(unit).foregroundStyle(.secondary) }
            }
            Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if let action {
                Button(action.0, action: action.1).buttonStyle(.link).font(.caption)
            }
        }
    }
}

struct ShareRow: View {
    let label: String
    let fraction: Double
    let trailing: String

    var body: some View {
        HStack(spacing: 8) {
            Text(label).lineLimit(1).frame(width: 90, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(Color.accentColor).frame(width: geometry.size.width * min(1, max(0, fraction)))
                }
            }
            .frame(height: 6)
            Text(trailing).monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
        }
        .font(.callout)
    }
}

enum InsightsFormat {
    static func number(_ value: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = Calendar.current.isDateInToday(date) ? .none : .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Parses the aggregator's local `yyyy-MM-dd` day keys.
    static func day(_ key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    static func duration(ms: Int) -> String {
        let seconds = ms / 1000
        if seconds >= 3600 { return "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}
