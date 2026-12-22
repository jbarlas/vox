import Foundation

public enum InsightsRange: String, CaseIterable, Codable, Sendable, Identifiable {
    case today
    case week
    case month
    case year
    case all

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .today: return "Today"
        case .week: return "Week"
        case .month: return "Month"
        case .year: return "Year"
        case .all: return "All time"
        }
    }

    /// Days covered, counting today; `nil` for all time.
    public var days: Int? {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        case .year: return 365
        case .all: return nil
        }
    }

    /// Start of the range in local time: midnight `days - 1` days ago.
    public func start(now: Date, calendar: Calendar) -> Date? {
        guard let days else { return nil }
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(days - 1), to: today)
    }
}

public struct InsightsTotals: Codable, Sendable, Equatable {
    public var words: Int
    public var sessions: Int
    public var speakingMs: Int
    /// Total words ÷ total speaking minutes over WPM-eligible sessions.
    public var avgWpm: Double?
    public var fillers: Int
    public var rawWords: Int

    public init(words: Int = 0, sessions: Int = 0, speakingMs: Int = 0, avgWpm: Double? = nil, fillers: Int = 0, rawWords: Int = 0) {
        self.words = words
        self.sessions = sessions
        self.speakingMs = speakingMs
        self.avgWpm = avgWpm
        self.fillers = fillers
        self.rawWords = rawWords
    }
}

public struct InsightsDailyPoint: Codable, Sendable, Equatable, Identifiable {
    /// Local calendar day, `yyyy-MM-dd`.
    public var date: String
    public var words: Int
    public var sessions: Int
    public var wpm: Double?
    public var id: String { date }
}

public struct InsightsStreak: Codable, Sendable, Equatable {
    public var current: Int
    public var best: Int
    public var bestStart: String?
    public var bestEnd: String?
}

public struct InsightsAppShare: Codable, Sendable, Equatable, Identifiable {
    /// `nil` for the "Other" bucket.
    public var bundleId: String?
    public var name: String
    public var sessions: Int
    /// Fraction of sessions that have an app, 0…1.
    public var share: Double
    public var id: String { bundleId ?? "other:\(name)" }
}

public struct InsightsTopicCount: Codable, Sendable, Equatable, Identifiable {
    public var topic: String
    public var sessions: Int
    public var id: String { topic }
}

/// One high-level category and the specific topics under it.
public struct InsightsCategoryCount: Codable, Sendable, Equatable, Identifiable {
    public var category: String
    public var sessions: Int
    /// Most common first, for the drill-down.
    public var topics: [InsightsTopicCount]
    public var id: String { category }
}

public struct InsightsAnalysisStatus: Codable, Sendable, Equatable {
    public var analyzed: Int = 0
    public var pending: Int = 0
    public var failed: Int = 0
    public var skipped: Int = 0
    /// Sessions the model put in a category (from the LLM, or moved by hand
    /// away from the LLM's category), and how many of those the user moved:
    /// the model's category misses. Older ✓/✗ marks are no longer counted.
    public var modelCategorized: Int = 0
    public var categoryMoved: Int = 0
    /// Sessions whose category came from the LLM, and how many of those the
    /// keyword rules over topic and summary put in the same category: a
    /// cheap, automatic agreement signal next to the hand marks.
    public var categoryCompared: Int = 0
    public var categoryAgreed: Int = 0
    /// Analysed sessions on the keyword fallback (no category from the LLM
    /// in the current list), which "Re-categorise" can fill in.
    public var categoryFromRules: Int = 0

    public init() {}

    /// Share of the model's categories the user moved.
    public var categoryMissRate: Double? { modelCategorized > 0 ? Double(categoryMoved) / Double(modelCategorized) : nil }
    public var categoryAgreement: Double? { categoryCompared > 0 ? Double(categoryAgreed) / Double(categoryCompared) : nil }
}

public struct InsightsTypingComparison: Codable, Sendable, Equatable {
    public var typingWpm: Int
    /// True when `typingWpm` is the general average, not the user's own.
    public var isAverage: Bool
    /// Speaking WPM ÷ typing WPM.
    public var ratio: Double?
}

/// Everything the pane, the popover card and `vox stats --json` show.
public struct InsightsReport: Codable, Sendable, Equatable {
    public var schemaVersion = 1
    public var range: InsightsRange
    /// First day included, `yyyy-MM-dd`; `nil` for all time.
    public var since: String?
    public var totals: InsightsTotals
    /// The same totals for the range just before this one (for "vs last
    /// week"); `nil` for all time.
    public var previousTotals: InsightsTotals?
    public var today: InsightsTotals
    public var week: InsightsTotals
    public var allTime: InsightsTotals
    /// One point per local day, oldest first, ending today.
    public var daily: [InsightsDailyPoint]
    public var streak: InsightsStreak
    public var topApps: [InsightsAppShare]
    public var topTopics: [InsightsTopicCount]
    /// Every category with at least one session, most sessions first.
    public var topCategories: [InsightsCategoryCount]
    public var analysis: InsightsAnalysisStatus
    public var typing: InsightsTypingComparison
}

/// One row of the Recent sessions list.
public struct InsightsSessionItem: Sendable, Equatable, Identifiable {
    public var row: InsightsRow
    public var analysis: AnalysisRecord?
    /// The category it counts under with the current list.
    public var category: String?
    /// The dictated text from session history, when it's there.
    public var text: InsightsSessionText?
    /// Why there's no text, once session history has been read.
    public var textMissing: InsightsTextMissing?
    public var id: UUID { row.id }

    public init(
        row: InsightsRow, analysis: AnalysisRecord?, category: String?,
        text: InsightsSessionText? = nil, textMissing: InsightsTextMissing? = nil
    ) {
        self.row = row
        self.analysis = analysis
        self.category = category
        self.text = text
        self.textMissing = textMissing
    }
    public var wpm: Double? { InsightsAggregator.wpm(of: row) }
}

/// Pure functions over stats rows. All "day" logic uses the passed calendar
/// (local time in the app), so tests can pin a time zone.
public enum InsightsAggregator {
    /// Sessions with less speaking time than this (after the trailing
    /// silence is taken off), or fewer spoken words, are left out of WPM: a
    /// two-word "okay thanks" in 0.8 s says nothing about speaking speed, and
    /// 4 words in 2.3 s of audio that ended on a 2 s silence would otherwise
    /// score 800 WPM.
    public static let minWPMSpeakingMs = 2_000
    public static let minWPMWords = 3

    /// Audio length minus the trailing silence that ended it.
    public static func speakingMs(of row: InsightsRow) -> Int {
        let audio = row.audioMs ?? 0
        let trailing = row.stopReason == .silence ? (row.silenceTimeoutMs ?? 0) : 0
        return max(0, audio - trailing)
    }

    /// Words actually spoken: whisper's output, before a mode expanded or
    /// condensed it. Rows without a raw count fall back to the delivered one.
    public static func spokenWords(of row: InsightsRow) -> Int {
        row.rawWords ?? row.words ?? 0
    }

    public static func isWPMEligible(_ row: InsightsRow) -> Bool {
        speakingMs(of: row) >= minWPMSpeakingMs && spokenWords(of: row) >= minWPMWords
    }

    public static func wpm(of row: InsightsRow) -> Double? {
        guard isWPMEligible(row) else { return nil }
        return Double(spokenWords(of: row)) / (Double(speakingMs(of: row)) / 60_000)
    }

    public static func totals(_ rows: [InsightsRow]) -> InsightsTotals {
        var totals = InsightsTotals()
        var wpmWords = 0
        var wpmMs = 0
        for row in rows {
            totals.sessions += 1
            totals.words += row.words ?? 0
            totals.rawWords += row.rawWords ?? 0
            totals.fillers += row.fillers ?? 0
            totals.speakingMs += speakingMs(of: row)
            if isWPMEligible(row) {
                wpmWords += spokenWords(of: row)
                wpmMs += speakingMs(of: row)
            }
        }
        if wpmMs > 0 {
            totals.avgWpm = Double(wpmWords) / (Double(wpmMs) / 60_000)
        }
        return totals
    }

    /// The IDs of the `limit` most recent sessions, newest first, whatever
    /// any range, search or filter shows.
    public static func mostRecent(_ rows: [InsightsRow], limit: Int) -> [UUID] {
        Array(rows.sorted { $0.startedAt > $1.startedAt }.prefix(max(0, limit)).map(\.id))
    }

    public static func rows(
        _ rows: [InsightsRow],
        in range: InsightsRange,
        now: Date,
        calendar: Calendar,
        since: Date? = nil,
        bundleID: String? = nil
    ) -> [InsightsRow] {
        let start = [range.start(now: now, calendar: calendar), since.map(calendar.startOfDay(for:))]
            .compactMap { $0 }.max()
        return rows.filter { row in
            if let start, row.startedAt < start { return false }
            if row.startedAt > now { return false }
            if let bundleID, row.app?.bundleID?.caseInsensitiveCompare(bundleID) != .orderedSame { return false }
            return true
        }
    }

    public static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func daily(_ rows: [InsightsRow], days: Int, now: Date, calendar: Calendar) -> [InsightsDailyPoint] {
        let today = calendar.startOfDay(for: now)
        var byDay: [String: [InsightsRow]] = [:]
        for row in rows { byDay[dayKey(row.startedAt, calendar: calendar), default: []].append(row) }
        return (0..<max(0, days)).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = dayKey(day, calendar: calendar)
            let totals = totals(byDay[key] ?? [])
            return InsightsDailyPoint(date: key, words: totals.words, sessions: totals.sessions, wpm: totals.avgWpm)
        }
    }

    /// Consecutive local days with at least one dictation that produced words.
    /// The current streak may end yesterday: today is not over yet.
    public static func streak(_ rows: [InsightsRow], now: Date, calendar: Calendar) -> InsightsStreak {
        let days = Set(rows.filter { ($0.words ?? 0) > 0 }.map { calendar.startOfDay(for: $0.startedAt) })
        guard !days.isEmpty else { return InsightsStreak(current: 0, best: 0) }

        let today = calendar.startOfDay(for: now)
        var current = 0
        var cursor = days.contains(today) ? today : calendar.date(byAdding: .day, value: -1, to: today)!
        while days.contains(cursor) {
            current += 1
            cursor = calendar.date(byAdding: .day, value: -1, to: cursor)!
        }

        var best = 0
        var bestStart: Date?
        var bestEnd: Date?
        for day in days.sorted() {
            // Only start counting at the first day of a run.
            if let previous = calendar.date(byAdding: .day, value: -1, to: day), days.contains(previous) { continue }
            var length = 1
            var end = day
            while let next = calendar.date(byAdding: .day, value: 1, to: end), days.contains(next) {
                length += 1
                end = next
            }
            if length > best {
                best = length
                bestStart = day
                bestEnd = end
            }
        }
        return InsightsStreak(
            current: current,
            best: best,
            bestStart: bestStart.map { dayKey($0, calendar: calendar) },
            bestEnd: bestEnd.map { dayKey($0, calendar: calendar) }
        )
    }

    /// Apps by session count. Sessions with no app (started from the popover,
    /// or recorded before Insights existed) are not counted. Past `limit`,
    /// the rest are folded into one "Other" entry.
    public static func topApps(_ rows: [InsightsRow], limit: Int = 5) -> [InsightsAppShare] {
        var counts: [String: (name: String, sessions: Int)] = [:]
        var total = 0
        for row in rows {
            guard let bundleID = row.app?.bundleID, !bundleID.isEmpty else { continue }
            total += 1
            let key = bundleID.lowercased()
            let name = row.app?.name ?? counts[key]?.name ?? bundleID
            counts[key] = (name, (counts[key]?.sessions ?? 0) + 1)
        }
        guard total > 0 else { return [] }
        let sorted = counts.map { (bundleID: $0.key, name: $0.value.name, sessions: $0.value.sessions) }
            .sorted { $0.sessions != $1.sessions ? $0.sessions > $1.sessions : $0.name < $1.name }
        let originalIDs = Dictionary(
            rows.compactMap { row in row.app?.bundleID.map { ($0.lowercased(), $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        var result = sorted.prefix(limit).map {
            InsightsAppShare(
                bundleId: originalIDs[$0.bundleID] ?? $0.bundleID,
                name: $0.name,
                sessions: $0.sessions,
                share: Double($0.sessions) / Double(total)
            )
        }
        let rest = sorted.dropFirst(limit).reduce(0) { $0 + $1.sessions }
        if rest > 0 {
            result.append(InsightsAppShare(bundleId: nil, name: "Other", sessions: rest, share: Double(rest) / Double(total)))
        }
        return result
    }

    /// Free-form topics, grouped case- and whitespace-insensitively.
    public static func topTopics(
        _ rows: [InsightsRow],
        analyses: [UUID: AnalysisRecord],
        limit: Int = 5
    ) -> [InsightsTopicCount] {
        var counts: [String: Int] = [:]
        for row in rows {
            guard let record = analyses[row.id], record.status == .analyzed,
                let topic = record.topic.map(InsightsText.normalizeTopic), !topic.isEmpty
            else { continue }
            counts[topic, default: 0] += 1
        }
        return counts.map { InsightsTopicCount(topic: $0.key, sessions: $0.value) }
            .sorted { $0.sessions != $1.sessions ? $0.sessions > $1.sessions : $0.topic < $1.topic }
            .prefix(limit)
            .map { $0 }
    }

    /// Rows the analyzer may send to the LLM: not from an app that is now
    /// excluded from Insights (the rule applies retroactively).
    public static func isAnalyzable(_ row: InsightsRow, config: InsightsConfig) -> Bool {
        config.exclusion(for: row.app?.bundleID)?.excludeFromInsights != true
    }

    /// Ids still waiting for analysis, newest first.
    public static func pendingIDs(
        _ rows: [InsightsRow],
        analyses: [UUID: AnalysisRecord],
        config: InsightsConfig,
        limit: Int? = nil
    ) -> [UUID] {
        let ids = rows
            .filter { isPending($0, analyses: analyses) && isAnalyzable($0, config: config) }
            .sorted { $0.startedAt > $1.startedAt }
            .map(\.id)
        return limit.map { Array(ids.prefix($0)) } ?? ids
    }

    /// Whether the analyzer still has work to do for `row`.
    public static func isPending(_ row: InsightsRow, analyses: [UUID: AnalysisRecord]) -> Bool {
        guard (row.words ?? 0) > 0 else { return false }
        guard let record = analyses[row.id] else { return true }
        return !record.isTerminal
    }

    /// Categories in the range, each with its topics.
    public static func topCategories(
        _ rows: [InsightsRow],
        analyses: [UUID: AnalysisRecord],
        categories list: [String],
        topicsPerCategory: Int = 8
    ) -> [InsightsCategoryCount] {
        let memo = InsightsCategories.Memo(list: list)
        var sessions: [String: Int] = [:]
        var topics: [String: [String: Int]] = [:]
        for row in rows {
            guard let record = analyses[row.id], let category = memo.effective(record) else { continue }
            sessions[category, default: 0] += 1
            if let topic = record.topic.map(InsightsText.normalizeTopic), !topic.isEmpty {
                topics[category, default: [:]][topic, default: 0] += 1
            }
        }
        let order = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1, $0) })
        return sessions.map { category, count in
            InsightsCategoryCount(
                category: category,
                sessions: count,
                topics: (topics[category] ?? [:])
                    .map { InsightsTopicCount(topic: $0.key, sessions: $0.value) }
                    .sorted { $0.sessions != $1.sessions ? $0.sessions > $1.sessions : $0.topic < $1.topic }
                    .prefix(topicsPerCategory)
                    .map { $0 }
            )
        }
        .sorted {
            $0.sessions != $1.sessions ? $0.sessions > $1.sessions : (order[$0.category] ?? 99) < (order[$1.category] ?? 99)
        }
    }

    /// Sessions the "Re-categorise with the LLM" pass would send, newest
    /// first: analysed, from an app still in Insights, not sorted by hand,
    /// and without a category from the current list. All time, not a range.
    public static func recategorizable(
        _ rows: [InsightsRow], analyses: [UUID: AnalysisRecord], config: InsightsConfig
    ) -> [AnalysisRecord] {
        let list = config.categoryList
        return rows.reversed().compactMap { row in
            guard isAnalyzable(row, config: config), let record = analyses[row.id], record.status == .analyzed,
                record.categorySource != .user,
                record.category.flatMap({ InsightsCategories.match($0, in: list) }) == nil
            else { return nil }
            return record
        }
    }

    public static func analysisStatus(
        _ rows: [InsightsRow],
        analyses: [UUID: AnalysisRecord],
        categories list: [String] = InsightsCategories.defaultList
    ) -> InsightsAnalysisStatus {
        var status = InsightsAnalysisStatus()
        let memo = InsightsCategories.Memo(list: list)
        for row in rows {
            switch analyses[row.id]?.status {
            case .analyzed?:
                status.analyzed += 1
                if let record = analyses[row.id] {
                    let stored = record.category.flatMap { InsightsCategories.match($0, in: list) }
                    if record.categorySource == .user {
                        // Moved by hand away from the model's category: a
                        // miss. Moved back to it: the model was right.
                        if let judged = record.categoryJudged, record.categoryVerdict == false {
                            status.modelCategorized += 1
                            if judged != (stored ?? memo.effective(record)) { status.categoryMoved += 1 }
                        }
                    } else if stored != nil {
                        status.modelCategorized += 1
                    }
                    if let stored, record.categorySource == .llm || record.categorySource == .llmFromSummary {
                        status.categoryCompared += 1
                        if memo.classify(topic: record.topic, summary: record.summary) == stored {
                            status.categoryAgreed += 1
                        }
                    }
                    if stored == nil { status.categoryFromRules += 1 }
                }
            case .failed?: status.failed += 1
            case .skipped?: status.skipped += 1
            case .retry?, nil:
                if isPending(row, analyses: analyses) { status.pending += 1 } else { status.skipped += 1 }
            }
        }
        return status
    }

    public static func typing(avgWpm: Double?, config: InsightsConfig) -> InsightsTypingComparison {
        let typing = config.comparisonTypingWPM
        return InsightsTypingComparison(
            typingWpm: typing,
            isAverage: !config.usesOwnTypingWPM,
            ratio: avgWpm.map { $0 / Double(typing) }
        )
    }

    public static func report(
        rows allRows: [InsightsRow],
        analyses: [UUID: AnalysisRecord],
        range: InsightsRange,
        config: InsightsConfig = .default,
        now: Date = Date(),
        calendar: Calendar = .current,
        since: Date? = nil,
        bundleID: String? = nil,
        dailyDays: Int = 30
    ) -> InsightsReport {
        let scoped = bundleID.map { id in allRows.filter { $0.app?.bundleID?.caseInsensitiveCompare(id) == .orderedSame } } ?? allRows
        let inRange = rows(scoped, in: range, now: now, calendar: calendar, since: since)
        let totals = totals(inRange)
        var previous: InsightsTotals?
        if let days = range.days, since == nil, let start = range.start(now: now, calendar: calendar),
            let previousStart = calendar.date(byAdding: .day, value: -days, to: start)
        {
            previous = self.totals(scoped.filter { $0.startedAt >= previousStart && $0.startedAt < start })
        }
        let sinceDate = [range.start(now: now, calendar: calendar), since.map(calendar.startOfDay(for:))].compactMap { $0 }.max()
        return InsightsReport(
            range: range,
            since: sinceDate.map { dayKey($0, calendar: calendar) },
            totals: totals,
            previousTotals: previous,
            today: self.totals(rows(scoped, in: .today, now: now, calendar: calendar)),
            week: self.totals(rows(scoped, in: .week, now: now, calendar: calendar)),
            allTime: self.totals(rows(scoped, in: .all, now: now, calendar: calendar)),
            daily: daily(scoped, days: dailyDays, now: now, calendar: calendar),
            streak: streak(scoped, now: now, calendar: calendar),
            topApps: topApps(inRange),
            topTopics: topTopics(inRange, analyses: analyses),
            topCategories: topCategories(inRange, analyses: analyses, categories: config.categoryList),
            analysis: analysisStatus(inRange, analyses: analyses, categories: config.categoryList),
            typing: typing(avgWpm: totals.avgWpm, config: config)
        )
    }

    /// Why a session has no text in Recent sessions. The settings are
    /// today's, so they're a likely cause, not a record of the time.
    public static func textMissing(
        _ row: InsightsRow, history: InsightsSessionText.Index, config: InsightsConfig, historyEnabled: Bool = true
    ) -> InsightsTextMissing {
        if history.ids.contains(row.id) { return .noText }
        if !historyEnabled { return .historyOff }
        if let app = row.app, config.exclusion(for: app.bundleID)?.skipSessionHistory == true {
            return .appSkipsHistory(appName: app.name ?? app.bundleID ?? "This app")
        }
        return .notInHistory
    }

    /// Newest first, optionally narrowed by a search (ignoring case and
    /// diacritics) over the dictated text (pasted and original, when
    /// `history` is given), the category, LLM topic and summary, the app
    /// name and the mode.
    public static func recent(
        _ rows: [InsightsRow],
        analyses: [UUID: AnalysisRecord],
        matching query: String = "",
        categories list: [String] = InsightsCategories.defaultList,
        inCategory: String? = nil,
        history: InsightsSessionText.Index? = nil,
        config: InsightsConfig = .default,
        historyEnabled: Bool = true,
        limit: Int? = nil
    ) -> [InsightsSessionItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let memo = InsightsCategories.Memo(list: list)
        let items = rows.sorted { $0.startedAt > $1.startedAt }
            .map { row -> InsightsSessionItem in
                let analysis = analyses[row.id]
                let text = history?.texts[row.id]
                return InsightsSessionItem(
                    row: row, analysis: analysis, category: analysis.flatMap { memo.effective($0) },
                    text: text,
                    textMissing: history.flatMap { text == nil ? textMissing(row, history: $0, config: config, historyEnabled: historyEnabled) : nil }
                )
            }
            .filter { item in inCategory.map { $0 == item.category } ?? true }
            .filter { item in
                guard !needle.isEmpty else { return true }
                if item.text?.contains(needle) == true { return true }
                let haystack = [item.category, item.analysis?.topic, item.analysis?.summary, item.row.app?.name, item.row.mode]
                return haystack.contains { $0.map { InsightsSessionText.find(needle, in: $0) != nil } ?? false }
            }
        return limit.map { Array(items.prefix($0)) } ?? items
    }
}
