import SwiftUI
import VoxKit

/// The popover's compact "Today" glance. Takes only an `InsightsModel`.
struct InsightsTodayCard: View {
    @ObservedObject var model: InsightsModel
    let openInsights: () -> Void

    private var report: InsightsReport { model.todayReport }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Today").font(.subheadline.bold())
                Spacer()
                if report.streak.current > 1 {
                    Text("\(report.streak.current)-day streak").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .bottom, spacing: 14) {
                metric(InsightsFormat.number(report.today.words), "words")
                metric(report.today.avgWpm.map { "\(Int($0.rounded()))" } ?? "–", "WPM")
                metric("\(report.today.sessions)", "sessions")
                Spacer(minLength: 4)
                weekBars
            }
            if !report.topApps.isEmpty {
                Text("Mostly in " + report.topApps.filter { $0.bundleId != nil }.prefix(2).map(\.name).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Button("Open Insights…", action: openInsights)
                .buttonStyle(.link)
                .font(.callout)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
    }

    private func metric(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.title3.bold()).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// Words per day for the last 7 days; today highlighted.
    private var weekBars: some View {
        let days = Array(report.daily.suffix(7))
        let maxWords = max(1, days.map(\.words).max() ?? 1)
        return HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(index == days.count - 1 ? Color.accentColor : Color.accentColor.opacity(0.35))
                        .frame(width: 8, height: max(2, 30 * CGFloat(day.words) / CGFloat(maxWords)))
                    Text(Self.weekdayInitial(day.date)).font(.system(size: 8)).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel("Words per day, last 7 days")
    }

    static func weekdayInitial(_ key: String) -> String {
        guard let date = InsightsFormat.day(key) else { return "" }
        let symbols = Calendar.current.veryShortWeekdaySymbols
        return symbols[Calendar.current.component(.weekday, from: date) - 1]
    }
}
