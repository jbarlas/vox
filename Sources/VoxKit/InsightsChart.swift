import Foundation

/// The Words-per-minute chart for one Insights range. Follows the range picker:
/// Today plots each dictation, Week and Month one point per day, All time one
/// per day up to `maxDailyPoints` days and one per week beyond.
public struct InsightsChartSeries: Sendable, Equatable {
    public enum Bucket: String, Sendable {
        case session
        case day
        case week
    }

    public struct Point: Sendable, Equatable, Identifiable {
        public var date: Date
        public var wpm: Double
        /// Runs of consecutive buckets share a segment; a day (or week) with
        /// no dictation starts a new one, so the line is broken there instead
        /// of bridging it.
        public var segment: Int
        public var id: Date { date }

        public init(date: Date, wpm: Double, segment: Int = 0) {
            self.date = date
            self.wpm = wpm
            self.segment = segment
        }
    }

    public var bucket: Bucket
    public var points: [Point]
    /// The x-axis domain: the whole range, so an empty stretch reads as empty
    /// rather than the line being stretched across the chart.
    public var start: Date
    public var end: Date
    /// WPM over the whole range (same as the Average speed card).
    public var average: Double?
    /// Shown in the chart's header, e.g. "last 7 days · daily".
    public var caption: String

    public init(bucket: Bucket, points: [Point], start: Date, end: Date, average: Double?, caption: String) {
        self.bucket = bucket
        self.points = points
        self.start = start
        self.end = end
        self.average = average
        self.caption = caption
    }

    public static let empty = InsightsChartSeries(
        bucket: .day, points: [], start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1),
        average: nil, caption: ""
    )

    /// Up to `count` evenly spaced tick dates, none in the last 15% of the
    /// domain (a label there is cut off at the chart's trailing edge). Daily
    /// and weekly charts step by whole days or weeks, so gaps are equal.
    public func axisTicks(count: Int = 4, calendar: Calendar = .current) -> [Date] {
        let span = end.timeIntervalSince(start)
        guard span > 0, count > 0 else { return [start] }
        let usable = span * 0.85
        let intervals = Double(max(1, count - 1))
        switch bucket {
        case .session:
            let step = usable / intervals
            return (0..<count).map { start.addingTimeInterval(step * Double($0)) }
        case .day, .week:
            let unit: Calendar.Component = bucket == .day ? .day : .weekOfYear
            let unitSeconds: Double = bucket == .day ? 86_400 : 7 * 86_400
            let step = max(1, Int((usable / intervals / unitSeconds).rounded()))
            var ticks: [Date] = []
            var index = 0
            while ticks.count < count,
                let date = calendar.date(byAdding: unit, value: step * index, to: calendar.startOfDay(for: start)),
                date.timeIntervalSince(start) <= usable
            {
                ticks.append(date)
                index += 1
            }
            return ticks
        }
    }
}

extension InsightsAggregator {
    public static let maxDailyPoints = 90

    public static func wpmSeries(
        _ allRows: [InsightsRow],
        range: InsightsRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> InsightsChartSeries {
        let inRange = rows(allRows, in: range, now: now, calendar: calendar)
        let average = totals(inRange).avgWpm
        let today = calendar.startOfDay(for: now)
        let endOfToday = calendar.date(byAdding: .day, value: 1, to: today) ?? now

        switch range {
        case .today:
            let points = inRange
                .compactMap { row in wpm(of: row).map { InsightsChartSeries.Point(date: row.startedAt, wpm: $0) } }
                .sorted { $0.date < $1.date }
            let first = points.first?.date ?? today
            // From the first dictation (rounded down to the hour) to now, so a
            // morning's dictations aren't squeezed into one corner of 24 hours.
            let hour = calendar.dateInterval(of: .hour, for: first)?.start ?? today
            let end = max(now, (points.last?.date ?? now).addingTimeInterval(60))
            return InsightsChartSeries(
                bucket: .session, points: points, start: hour, end: end,
                average: average, caption: "today · each dictation"
            )
        case .all:
            let firstDay = inRange.map(\.startedAt).min().map(calendar.startOfDay(for:)) ?? today
            let days = (calendar.dateComponents([.day], from: firstDay, to: today).day ?? 0) + 1
            if days <= maxDailyPoints {
                return dailySeries(inRange, from: firstDay, days: days, end: endOfToday, average: average,
                                   caption: "all time · daily", calendar: calendar)
            }
            return weeklySeries(inRange, from: firstDay, to: endOfToday, average: average, calendar: calendar)
        default:
            let days = range.days ?? 7
            let start = range.start(now: now, calendar: calendar) ?? today
            return dailySeries(inRange, from: start, days: days, end: endOfToday, average: average,
                               caption: "last \(days) days · daily", calendar: calendar)
        }
    }

    private static func dailySeries(
        _ rows: [InsightsRow], from start: Date, days: Int, end: Date, average: Double?, caption: String,
        calendar: Calendar
    ) -> InsightsChartSeries {
        var byDay: [Date: [InsightsRow]] = [:]
        for row in rows { byDay[calendar.startOfDay(for: row.startedAt), default: []].append(row) }
        var points: [InsightsChartSeries.Point] = []
        var segment = 0
        var previousOffset: Int?
        for offset in 0..<max(0, days) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: start),
                let wpm = totals(byDay[day] ?? []).avgWpm
            else { continue }
            if let previousOffset, offset != previousOffset + 1 { segment += 1 }
            previousOffset = offset
            points.append(InsightsChartSeries.Point(date: day, wpm: wpm, segment: segment))
        }
        return InsightsChartSeries(bucket: .day, points: points, start: start, end: end, average: average, caption: caption)
    }

    private static func weeklySeries(
        _ rows: [InsightsRow], from start: Date, to end: Date, average: Double?, calendar: Calendar
    ) -> InsightsChartSeries {
        var byWeek: [Date: [InsightsRow]] = [:]
        for row in rows {
            let week = calendar.dateInterval(of: .weekOfYear, for: row.startedAt)?.start ?? calendar.startOfDay(for: row.startedAt)
            byWeek[week, default: []].append(row)
        }
        var points: [InsightsChartSeries.Point] = []
        var segment = 0
        for week in byWeek.keys.sorted() {
            guard let wpm = totals(byWeek[week] ?? []).avgWpm else { continue }
            if let last = points.last?.date,
                calendar.date(byAdding: .weekOfYear, value: 1, to: last) != week
            {
                segment += 1
            }
            points.append(InsightsChartSeries.Point(date: week, wpm: wpm, segment: segment))
        }
        let first = points.first?.date ?? start
        return InsightsChartSeries(bucket: .week, points: points, start: first, end: end, average: average,
                                   caption: "all time · weekly")
    }
}

/// How many sessions in a range carry no app, and why.
public struct InsightsAppCoverage: Sendable, Equatable {
    public var withApp = 0
    /// Recreated from session history, which never stored the app.
    public var backfilled = 0
    /// Popover/CLI dictations (Vox or a terminal was frontmost), or app
    /// recording was off at the time.
    public var otherwise = 0

    public init() {}

    public init(_ rows: [InsightsRow]) {
        for row in rows {
            if row.app != nil {
                withApp += 1
            } else if row.source == .backfill {
                backfilled += 1
            } else {
                otherwise += 1
            }
        }
    }

    /// True when nothing in the range could have an app because it all
    /// predates app tracking.
    public var onlyPredatesTracking: Bool { withApp == 0 && otherwise == 0 && backfilled > 0 }
}
