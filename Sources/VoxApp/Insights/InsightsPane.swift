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
                .padding(16)
        } else {
            InsightsDashboard(model: model, onPrivacy: { showingPrivacy = true })
        }
    }
}

struct InsightsDashboard: View {
    @ObservedObject var model: InsightsModel
    let onPrivacy: () -> Void
    @State private var showingTypingSheet = false
    @State private var showingCategoriesSheet = false
    /// Width of the content column, measured, to pick a layout.
    @State private var contentWidth: CGFloat = 640

    private var report: InsightsReport { model.report }
    static let spacing: CGFloat = 12
    /// Four stat cards in one row from here; two by two below.
    static let fourAcrossWidth: CGFloat = 560
    /// Apps and Topics side by side from here; stacked below.
    static let twoColumnWidth: CGFloat = 500
    /// Recent sessions rows show the summary from here; narrower, only the
    /// category and topic (the summary is in the ✓ popover).
    static let summaryWidth: CGFloat = 620

    var body: some View {
        // The scroll view runs edge to edge (Settings adds no padding around
        // this pane), so content scrolls under the window edge instead of
        // being clipped 16 pt short of it, and ends with real bottom padding.
        ScrollView {
            VStack(alignment: .leading, spacing: Self.spacing) {
                header
                if !model.settings.isEnabled {
                    InsightsCard {
                        Text("Usage stats are off. Turn them on in Privacy & data.")
                            .foregroundStyle(.secondary)
                    }
                }
                statCards
                wpmChart
                if contentWidth >= Self.twoColumnWidth {
                    EqualHeightRow {
                        appsCard
                        topicsCard
                    }
                } else {
                    appsCard
                    topicsCard
                }
                recentCard
                footer
            }
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { contentWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { contentWidth = $0 }
            })
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 28)
        }
        .sheet(isPresented: $showingTypingSheet) {
            TypingSpeedSheet(model: model, isPresented: $showingTypingSheet)
        }
        .sheet(isPresented: $showingCategoriesSheet) {
            CategoriesSheet(model: model, isPresented: $showingCategoriesSheet)
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            Text("Insights").font(.title2.bold())
            Spacer(minLength: 12)
            Picker("Range", selection: $model.range) {
                ForEach([InsightsRange.today, .week, .month, .all]) { range in
                    Text(range.title).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }

    // MARK: Stat cards

    /// Four in a row when they fit at a readable width, otherwise two by two.
    /// Every card has the same height (the tallest one's) and top edge.
    @ViewBuilder
    private var statCards: some View {
        if contentWidth >= Self.fourAcrossWidth {
            EqualHeightRow {
                wordsCard
                speedCard
                fillerCard
                streakCard
            }
        } else {
            VStack(spacing: Self.spacing) {
                EqualHeightRow {
                    wordsCard
                    speedCard
                }
                EqualHeightRow {
                    fillerCard
                    streakCard
                }
            }
        }
    }

    private var wordsCard: some View {
        StatCard(title: "Words dictated", value: InsightsFormat.number(report.totals.words), unit: nil) {
            Text(InsightsFormat.count(report.totals.sessions, "session"))
            if let change = changeLine { Text(change) }
        }
    }

    private var speedCard: some View {
        StatCard(
            title: "Average speed",
            value: report.totals.avgWpm.map { InsightsFormat.number(Int($0.rounded())) } ?? "–",
            unit: "WPM"
        ) {
            Text(typingCaption)
            Button(typingLink) { showingTypingSheet = true }
                .buttonStyle(.link)
                .foregroundStyle(Color.accentColor)
                .help("Set your own typing speed, or take a quick typing test")
        }
    }

    private var fillerCard: some View {
        StatCard(title: "Filler words", value: InsightsFormat.number(report.totals.fillers), unit: nil) {
            Text(fillerCaption)
        }
    }

    private var streakCard: some View {
        StatCard(
            title: "Streak",
            value: "\(report.streak.current)",
            unit: report.streak.current == 1 ? "day" : "days"
        ) {
            Text("Best: \(InsightsFormat.count(report.streak.best, "day"))")
        }
    }

    private var changeLine: String? {
        guard report.totals.sessions > 0, let previous = report.previousTotals, previous.words > 0 else { return nil }
        let change = Double(report.totals.words - previous.words) / Double(previous.words) * 100
        return String(format: "%@%.0f%% vs previous %@", change >= 0 ? "▲ " : "▼ ", abs(change), previousLabel)
    }

    private var previousLabel: String {
        switch report.range {
        case .today: return "day"
        case .week: return "week"
        case .month: return "30 days"
        case .year: return "year"
        case .all: return "period"
        }
    }

    private var typingCaption: String {
        let typing = report.typing
        guard let ratio = typing.ratio else { return typing.isAverage ? "vs average typing" : "vs your typing" }
        return String(format: "≈ %.1f× %@", ratio, typing.isAverage ? "average typing" : "your typing")
    }

    private var typingLink: String {
        let typing = report.typing
        return typing.isAverage ? "Typing: \(typing.typingWpm) WPM avg…" : "Typing: \(typing.typingWpm) WPM…"
    }

    private var fillerCaption: String {
        guard report.totals.rawWords > 0 else { return "in raw transcripts" }
        let share = Double(report.totals.fillers) / Double(report.totals.rawWords) * 100
        return String(format: "%.1f%% of raw words", share)
    }

    // MARK: Chart

    private var wpmChart: some View {
        let series = model.chart
        return InsightsCard {
            HStack(alignment: .firstTextBaseline) {
                Text("Words per minute").font(.headline)
                Spacer()
                Text(chartCaption(series)).font(.caption).foregroundStyle(.secondary)
            }
            if series.points.isEmpty {
                Text("No dictations long enough to measure in this range.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 150)
            } else {
                WPMChart(series: series).frame(height: 160)
            }
        }
    }

    private func chartCaption(_ series: InsightsChartSeries) -> String {
        guard let average = series.average else { return series.caption }
        return "avg \(Int(average.rounded())) · \(series.caption)"
    }

    // MARK: Apps

    private var appsCard: some View {
        InsightsCard {
            CardHeader(title: "Where you dictate", trailing: "share of sessions")
            if !model.settings.recordsApp {
                Text("App recording is off (Privacy & data).")
                    .font(.callout).foregroundStyle(.secondary)
            } else if report.topApps.isEmpty {
                Text(noAppsText).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(report.topApps) { app in
                ShareRow(label: app.name, fraction: app.share, trailing: InsightsFormat.percent(app.share))
            }
            if !report.topApps.isEmpty, model.appless.backfilled > 0 {
                Text("\(InsightsFormat.count(model.appless.backfilled, "earlier session")) from before app tracking not counted")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var noAppsText: String {
        if model.appless.onlyPredatesTracking {
            return "App tracking starts with this version. Sessions recorded before it have no app; "
                + "the next hotkey dictation will show here."
        }
        if model.appless.otherwise > 0 {
            return "No app for these sessions. Popover and command-line dictations aren't tied to an app."
        }
        return "No dictations in this range."
    }

    // MARK: Categories

    private var topicsCard: some View {
        InsightsCard {
            HStack(alignment: .firstTextBaseline) {
                Text("Top categories").font(.headline).lineLimit(1)
                Spacer(minLength: 8)
                Button("Edit…") { showingCategoriesSheet = true }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Edit the category list the LLM chooses from")
            }
            if !model.settings.analysisEnabled && report.topCategories.isEmpty {
                Text("Categories come from the optional LLM analysis, which is off. Turn it on in Privacy & data.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if report.topCategories.isEmpty {
                Text("No analysed sessions in this range yet.").font(.callout).foregroundStyle(.secondary)
            }
            let maxCount = report.topCategories.map(\.sessions).max() ?? 1
            ForEach(report.topCategories.prefix(6)) { category in
                CategoryRow(
                    category: category,
                    fraction: Double(category.sessions) / Double(maxCount),
                    expanded: model.expandedCategory == category.category,
                    toggle: {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            model.expandedCategory = model.expandedCategory == category.category ? nil : category.category
                        }
                    },
                    showSessions: { model.categoryFilter = category.category }
                )
            }
            if report.topCategories.count > 6 {
                Text("+ \(report.topCategories.count - 6) more").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text(analysisLine).font(.caption).foregroundStyle(.secondary)
            if let accuracy = accuracyLine {
                Text(accuracy).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.uncategorized > 0, model.settings.analysisEnabled, !model.isAnalyzing {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(InsightsFormat.count(model.uncategorized, "session")) (all time) sorted by keyword rules.")
                        .foregroundStyle(.secondary)
                    Button("Re-categorise with the LLM…") { model.recategorize() }
                        .buttonStyle(.link)
                        .help("Sends only the stored topic and summary of each session, never the transcript.")
                }
                .font(.caption)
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
        if let accuracy = status.categoryAccuracy {
            parts.append("categories \(status.categoryCorrect)/\(status.categoryMarked) (\(InsightsFormat.percent(accuracy)))")
        }
        if let accuracy = status.topicAccuracy {
            parts.append("topics \(status.topicCorrect)/\(status.topicMarked) (\(InsightsFormat.percent(accuracy)))")
        }
        if let accuracy = status.summaryAccuracy {
            parts.append("summaries \(status.summaryCorrect)/\(status.summaryMarked) (\(InsightsFormat.percent(accuracy)))")
        }
        var lines: [String] = []
        if !parts.isEmpty { lines.append("Spot-check: " + parts.joined(separator: ", ") + " marked correct") }
        if let agreement = status.categoryAgreement {
            lines.append("Keyword rules agree with the LLM's category on \(status.categoryAgreed)/\(status.categoryCompared) (\(InsightsFormat.percent(agreement)))")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Recent sessions

    /// Topic/summary column and ✓/✗ only matter once there is analysis.
    private var showsAnalysis: Bool {
        model.settings.analysisEnabled || model.recent.contains { $0.analysis?.status == .analyzed }
    }

    private var recentCard: some View {
        InsightsCard {
            HStack(spacing: 12) {
                Text("Recent sessions").font(.headline).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                if let filter = model.categoryFilter {
                    FilterChip(label: filter) { model.categoryFilter = nil }
                }
                TextField(showsAnalysis ? "Search apps, categories, topics" : "Search apps", text: $model.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 120, maxWidth: 220)
                    .onChange(of: model.searchQuery) { _ in model.searchChanged() }
            }
            if showsAnalysis {
                Text("Each session gets a category from your list, a specific topic and a one-line summary, so past dictations can be scanned and searched without keeping the transcript here. Use ✓ on a row to check the model's work.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.recent.isEmpty {
                Text(model.searchQuery.isEmpty && model.categoryFilter == nil ? "No dictations in this range." : "No matches.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.recent.prefix(50)) { item in
                        RecentSessionRow(
                            item: item, model: model, showsAnalysis: showsAnalysis,
                            showsSummary: contentWidth >= Self.summaryWidth
                        )
                        Divider()
                    }
                }
            }
            if showsAnalysis {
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
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                footerNote
                Spacer()
                footerLinks
            }
            VStack(alignment: .leading, spacing: 6) {
                footerNote
                footerLinks
            }
        }
    }

    private var footerNote: some View {
        Label("Stored only on this Mac · no transcript text in stats", systemImage: "lock.fill")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var footerLinks: some View {
        HStack(spacing: 12) {
            if let message = model.statusMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Button("Privacy & data…", action: onPrivacy).buttonStyle(.link)
            Button("Export JSON…") { model.exportJSON() }.buttonStyle(.link)
        }
        .fixedSize()
    }
}

/// A row of equal-width cards that all take the height of the tallest one,
/// top-aligned.
private struct EqualHeightRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: InsightsDashboard.spacing) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CardHeader: View {
    let title: String
    let trailing: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline).lineLimit(1)
            Spacer(minLength: 8)
            Text(trailing).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct WPMChart: View {
    let series: InsightsChartSeries

    var body: some View {
        Chart {
            ForEach(series.points) { point in
                // One series per run of consecutive days (or weeks): an empty
                // day breaks the line instead of being bridged.
                let run = "run \(point.segment)"
                if series.bucket != .session {
                    AreaMark(x: .value("Day", point.date), y: .value("WPM", point.wpm), series: .value("Run", run), stacking: .unstacked)
                        .foregroundStyle(Color.accentColor.opacity(0.12))
                        .interpolationMethod(.monotone)
                }
                LineMark(x: .value("Day", point.date), y: .value("WPM", point.wpm), series: .value("Run", run))
                    .foregroundStyle(Color.accentColor)
                    .interpolationMethod(.monotone)
                // Every point is marked, so a day standing alone between gaps
                // still shows.
                PointMark(x: .value("Day", point.date), y: .value("WPM", point.wpm))
                    .foregroundStyle(Color.accentColor)
                    .symbolSize(series.bucket == .session ? 24 : 14)
            }
            // Average for the selected range; its value is in the header, so
            // no label sits on top of the line.
            if let average = series.average {
                RuleMark(y: .value("Average", average))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .foregroundStyle(.secondary)
            }
        }
        .chartXScale(domain: series.start...series.end)
        .chartXAxis {
            AxisMarks(values: series.axisTicks()) { _ in
                AxisGridLine()
                AxisValueLabel(format: tickFormat, anchor: .topLeading)
            }
        }
    }

    private var tickFormat: Date.FormatStyle {
        switch series.bucket {
        case .session: return .dateTime.hour().minute()
        case .day, .week: return .dateTime.month(.abbreviated).day()
        }
    }
}

private struct RecentSessionRow: View {
    let item: InsightsSessionItem
    @ObservedObject var model: InsightsModel
    let showsAnalysis: Bool
    var showsSummary = true

    /// One line: time · words · WPM · app · topic and summary.
    var body: some View {
        HStack(spacing: 12) {
            Text(InsightsFormat.time(item.row.startedAt))
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 136, alignment: .leading)
            Text(InsightsFormat.count(item.row.words ?? 0, "word"))
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)
            Text(item.wpm.map { "\(Int($0.rounded())) WPM" } ?? "–")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)
            Text(appLabel)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(minWidth: 40, maxWidth: showsAnalysis ? 110 : .infinity, alignment: .leading)
            if showsAnalysis {
                analysisContent.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
            }
        }
        .font(.callout)
        .padding(.vertical, 5)
    }

    private var appLabel: String {
        if let name = item.row.app?.name { return name }
        switch item.row.source {
        case .popover?: return "Popover"
        case .cli?: return "Command line"
        default: return ""
        }
    }

    @ViewBuilder
    private var analysisContent: some View {
        switch item.analysis?.status {
        case .analyzed?:
            HStack(spacing: 6) {
                if let category = item.category {
                    CategoryChip(name: category, byHand: item.analysis?.categorySource == .user)
                        .layoutPriority(2)
                }
                if let topic = item.analysis?.topic, !topic.isEmpty {
                    // The topic wins space over the summary, which is in
                    // the tooltip and the ✓ popover anyway.
                    Text(topic).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .layoutPriority(1)
                }
                if showsSummary, let summary = item.analysis?.summary {
                    Text(summary).lineLimit(1).truncationMode(.tail).help(summary)
                }
                Spacer(minLength: 0)
                SpotCheckButton(item: item, model: model)
                    .frame(width: 18, alignment: .trailing)
                    .layoutPriority(3)
            }
        case .failed?:
            Text("Analysis failed").font(.caption).foregroundStyle(.secondary)
                .help(item.analysis?.error ?? "unknown error")
        case .skipped?:
            Text("Not analyzed: no longer in history").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        case .retry?, nil:
            Text(model.settings.analysisEnabled ? "Not analyzed yet" : "").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// The high-level category, tinted, with a pencil when set by hand.
private struct CategoryChip: View {
    let name: String
    var byHand = false

    var body: some View {
        HStack(spacing: 3) {
            Text(name)
            if byHand { Image(systemName: "pencil").imageScale(.small) }
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        .fixedSize(horizontal: false, vertical: true)
        .help(name)
    }
}

private struct FilterChip: View {
    let label: String
    let clear: () -> Void

    var body: some View {
        Button(action: clear) {
            HStack(spacing: 4) {
                Text(label).lineLimit(1)
                Image(systemName: "xmark.circle.fill")
            }
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .help("Show every category")
        .fixedSize()
    }
}

/// One category in Top categories. Clicking it shows the specific topics
/// under it, and a link that narrows Recent sessions to it.
private struct CategoryRow: View {
    let category: InsightsCategoryCount
    let fraction: Double
    let expanded: Bool
    let toggle: () -> Void
    let showSessions: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    ShareRow(label: category.category, fraction: fraction, trailing: "\(category.sessions)")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show the topics in \(category.category)")
            if expanded {
                FlowLayout(spacing: 4) {
                    ForEach(category.topics) { topic in
                        Text(topic.sessions > 1 ? "\(topic.topic) · \(topic.sessions)" : topic.topic)
                            .font(.caption)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                }
                .padding(.leading, 16)
                Button("Show these sessions", action: showSessions)
                    .buttonStyle(.link)
                    .font(.caption)
                    .padding(.leading, 16)
            }
        }
    }
}

/// ✓ in a row: a popover to mark the category, topic and summary right or
/// wrong, or move the session to another category.
private struct SpotCheckButton: View {
    let item: InsightsSessionItem
    @ObservedObject var model: InsightsModel
    @State private var open = false

    private var analysis: AnalysisRecord? { item.analysis }
    private var anyMarked: Bool {
        analysis?.categoryVerdict != nil || analysis?.topicVerdict != nil || analysis?.summaryVerdict != nil
    }

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: anyMarked ? "checkmark.circle.fill" : "checkmark.circle")
                .foregroundStyle(anyMarked ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .help("Check the category, topic and summary")
        .popover(isPresented: $open, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Is this right?").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("Category").foregroundStyle(.secondary)
                        Menu(item.category ?? "–") {
                            ForEach(model.settings.categoryList, id: \.self) { name in
                                Button(name) { model.setCategory(item.id, to: name) }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Move this session to another category")
                        if analysis?.categorySource == .user {
                            Text("set by you").font(.caption).foregroundStyle(.secondary)
                        } else {
                            VerdictButtons(verdict: categoryVerdict, label: "category") { model.mark(item.id, category: .some($0)) }
                        }
                    }
                    GridRow {
                        Text("Topic").foregroundStyle(.secondary)
                        Text(analysis?.topic ?? "–").lineLimit(1)
                        VerdictButtons(verdict: analysis?.topicVerdict, label: "topic") { model.mark(item.id, topic: .some($0)) }
                    }
                    GridRow {
                        Text("Summary").foregroundStyle(.secondary)
                        Text(analysis?.summary ?? "–").frame(maxWidth: 260, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        VerdictButtons(verdict: analysis?.summaryVerdict, label: "summary") { model.mark(item.id, summary: .some($0)) }
                    }
                }
                Text("Marks feed the spot-check accuracy under Top categories.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
        }
    }

    /// A category mark only shows while the session is still in the category
    /// it was given to.
    private var categoryVerdict: Bool? {
        guard let verdict = analysis?.categoryVerdict else { return nil }
        if let judged = analysis?.categoryJudged, judged != item.category { return nil }
        return verdict
    }
}

/// Lays chips out left to right, wrapping onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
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
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
    }
}

/// Title, big number, then up to two caption lines (text or a link). The
/// card's height comes from its row (`EqualHeightRow`), so a card with an
/// extra line doesn't stand taller than its neighbours.
private struct StatCard<Caption: View>: View {
    let title: String
    let value: String
    let unit: String?
    @ViewBuilder let caption: Caption

    var body: some View {
        InsightsCard {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 26, weight: .semibold)).monospacedDigit().lineLimit(1)
                if let unit { Text(unit).foregroundStyle(.secondary).lineLimit(1) }
            }
            .minimumScaleFactor(0.7)
            VStack(alignment: .leading, spacing: 2) {
                caption
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
    }
}

struct ShareRow: View {
    let label: String
    let fraction: Double
    let trailing: String

    var body: some View {
        HStack(spacing: 8) {
            Text(label).lineLimit(1).truncationMode(.tail).frame(width: 110, alignment: .leading).help(label)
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

    /// "1 word", "18 words", "1,204 sessions".
    static func count(_ value: Int, _ noun: String) -> String {
        "\(number(value)) \(noun)\(value == 1 ? "" : "s")"
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    /// One line: "11:16 PM" today, "Yesterday 11:16 PM", "Dec 18, 11:16 PM".
    static func time(_ date: Date, calendar: Calendar = .current) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return clock }
        if calendar.isDateInYesterday(date) { return "Yesterday \(clock)" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        let day = sameYear
            ? date.formatted(.dateTime.month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
        return "\(day), \(clock)"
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
