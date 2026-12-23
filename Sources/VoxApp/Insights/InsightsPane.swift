import Charts
import SwiftUI
import VoxKit

/// Vox window › Insights: stats and charts, read-only. The sessions behind
/// them are in History; every control over the data is in Privacy & data.
struct InsightsPane: View {
    @ObservedObject var model: InsightsModel
    /// Opens History (a category's "Show these sessions").
    var showHistory: () -> Void = {}

    var body: some View {
        InsightsDashboard(model: model, showHistory: showHistory)
    }
}

struct InsightsDashboard: View {
    @ObservedObject var model: InsightsModel
    var showHistory: () -> Void = {}
    @State private var showingTypingSheet = false
    /// Width of the content column, measured, to pick a layout.
    @State private var contentWidth: CGFloat = 640

    private var report: InsightsReport { model.report }
    static let spacing: CGFloat = 12
    /// Four stat cards in one row from here; two by two below.
    static let fourAcrossWidth: CGFloat = 560
    /// Apps and Topics side by side from here; stacked below.
    static let twoColumnWidth: CGFloat = 500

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
                            .foregroundStyle(VoxTheme.secondaryText)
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
                footer
            }
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { contentWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { contentWidth = $0 }
            })
            .buttonStyle(VoxCapsuleButtonStyle(kind: .secondary, size: .small))
            .voxGlassGroup()
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .sheet(isPresented: $showingTypingSheet) {
            TypingSpeedSheet(model: model, isPresented: $showingTypingSheet)
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            Text("Insights").font(VoxTheme.titleFont)
            Spacer(minLength: 12)
            RangePills(model: model)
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
            // An SF Symbol arrow, not a ▲/▼ glyph.
            if let change = changeLine {
                // Read as "up 173% vs previous …", not "Up Arrow".
                Text(Image(systemName: change.up ? "arrow.up" : "arrow.down")).accessibilityLabel(change.up ? "up" : "down")
                    + Text(" " + change.text)
            }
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
                .voxLink()
                .foregroundStyle(VoxTheme.accentText)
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

    private var changeLine: (up: Bool, text: String)? {
        guard report.totals.sessions > 0, let previous = report.previousTotals, previous.words > 0 else { return nil }
        let change = Double(report.totals.words - previous.words) / Double(previous.words) * 100
        return (change >= 0, String(format: "%.0f%% vs previous %@", abs(change), previousLabel))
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
                Text(chartCaption(series)).font(.caption).foregroundStyle(VoxTheme.secondaryText)
            }
            if series.points.isEmpty {
                Text("No dictations long enough to measure in this range.")
                    .foregroundStyle(VoxTheme.secondaryText)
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
                    .font(.callout).foregroundStyle(VoxTheme.secondaryText)
            } else if report.topApps.isEmpty {
                Text(noAppsText).font(.callout).foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(report.topApps) { app in
                ShareRow(label: app.name, fraction: app.share, trailing: InsightsFormat.percent(app.share))
            }
            if !report.topApps.isEmpty, model.appless.backfilled > 0 {
                Text("\(InsightsFormat.count(model.appless.backfilled, "earlier session")) from before app tracking not counted")
                    .font(.caption).foregroundStyle(VoxTheme.secondaryText)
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
            CardHeader(title: "Top categories", trailing: "sessions")
            if !model.settings.analysisEnabled && report.topCategories.isEmpty {
                Text("Categories come from the optional LLM analysis, which is off. Turn it on in Privacy & data.")
                    .font(.callout)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if report.topCategories.isEmpty {
                Text("No analysed sessions in this range yet.").font(.callout).foregroundStyle(VoxTheme.secondaryText)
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
                    showSessions: {
                        model.categoryFilter = category.category
                        showHistory()
                    }
                )
            }
            if report.topCategories.count > 6 {
                Text("+ \(report.topCategories.count - 6) more").font(.caption).foregroundStyle(VoxTheme.secondaryText)
            }
            Spacer(minLength: 0)
            Text(analysisLine).font(.caption).foregroundStyle(VoxTheme.secondaryText)
            if let waiting = model.waitingMessage {
                Text(waiting).font(.caption).foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let accuracy = accuracyLine {
                Text(accuracy).font(.caption).foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.uncategorized > 0, model.settings.analysisEnabled, !model.isAnalyzing {
                Text("\(InsightsFormat.count(model.uncategorized, "session")) (all time) sorted by keyword rules; re-categorise them in Privacy & data.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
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
        var lines: [String] = []
        if let missRate = status.categoryMissRate, status.categoryMoved > 0 {
            lines.append("You moved \(status.categoryMoved) of \(status.modelCategorized) sessions the LLM categorised (\(InsightsFormat.percent(missRate)))")
        }
        if let agreement = status.categoryAgreement {
            lines.append("Keyword rules agree with the LLM's category on \(status.categoryAgreed)/\(status.categoryCompared) (\(InsightsFormat.percent(agreement)))")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private var footer: some View {
        Label("Stored only on this Mac · stats keep no text · the sessions are in History", systemImage: "lock.fill")
            .font(.caption)
            .foregroundStyle(VoxTheme.secondaryText)
            .lineLimit(1)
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
            Text(trailing).font(.caption).foregroundStyle(VoxTheme.secondaryText).lineLimit(1)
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
                        .foregroundStyle(VoxTheme.accent.opacity(0.12)) // contrast-ok: chart area fill
                        .interpolationMethod(.monotone)
                }
                LineMark(x: .value("Day", point.date), y: .value("WPM", point.wpm), series: .value("Run", run))
                    .foregroundStyle(VoxTheme.accentText)
                    .interpolationMethod(.monotone)
                // Every point is marked, so a day standing alone between gaps
                // still shows.
                PointMark(x: .value("Day", point.date), y: .value("WPM", point.wpm))
                    .foregroundStyle(VoxTheme.accentText)
                    .symbolSize(series.bucket == .session ? 24 : 14)
            }
            // Average for the selected range; its value is in the header, so
            // no label sits on top of the line.
            if let average = series.average {
                RuleMark(y: .value("Average", average))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    // Charts draws `.secondary` light blue; the average is indigo.
                    .foregroundStyle(VoxTheme.accent.opacity(0.7)) // contrast-ok: chart rule line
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
                        .foregroundStyle(VoxTheme.secondaryText)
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
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                }
                .padding(.leading, 16)
                Button("Show these sessions", action: showSessions)
                    .voxLink()
                    .font(.caption)
                    .padding(.leading, 16)
            }
        }
    }
}

/// ✓ in a row: a popover to mark the category, topic and summary right or
/// wrong, or move the session to another category.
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

struct InsightsCard<Content: View>: View {
    /// A surface that can grow very tall (History's feed): see `voxCard(large:)`.
    var large = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .voxCard(large: large)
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
            Text(title).font(.caption).foregroundStyle(VoxTheme.secondaryText).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 26, weight: .semibold)).monospacedDigit().lineLimit(1)
                if let unit { Text(unit).foregroundStyle(VoxTheme.secondaryText).lineLimit(1) }
            }
            .minimumScaleFactor(0.7)
            VStack(alignment: .leading, spacing: 2) {
                caption
            }
            .font(.caption)
            .foregroundStyle(VoxTheme.secondaryText)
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
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(VoxTheme.accent).frame(width: geometry.size.width * min(1, max(0, fraction)))
                }
            }
            .frame(height: 6)
            Text(trailing).monospacedDigit().foregroundStyle(VoxTheme.secondaryText).frame(width: 40, alignment: .trailing)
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

    /// "11:16 PM".
    static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// Recent sessions' day headers: "Today", "Yesterday", "Dec 18".
    static func dayHeader(_ date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        return sameYear
            ? date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    /// Paragraphs and list items on one line, for a two-line preview.
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// "smooth" → "Smooth".
    static func modeName(_ mode: String) -> String {
        mode.prefix(1).uppercased() + mode.dropFirst()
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

/// The Today / Week / Month / All pills shared by Insights and History.
struct RangePills: View {
    @ObservedObject var model: InsightsModel

    var body: some View {
        PillPicker(
            label: "Range",
            items: [InsightsRange.today, .week, .month, .all].map { ($0, $0.title) },
            selection: $model.range
        )
    }
}
