import ArgumentParser
import Foundation
import VoxKit

extension InsightsRange: ExpressibleByArgument {}

/// `vox stats`: a thin wrapper over the VoxKit Insights store and aggregator,
/// which the menu bar app's Insights pane uses too.
struct Stats: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stats",
        abstract: "Show dictation stats (Insights), run the LLM analysis, or delete Insights data.",
        discussion: """
            Reads insights.jsonl and insights-analysis.jsonl in the support \
            directory; works without the menu bar app running. Stats rows hold \
            counts only, never transcript text.
            """,
        subcommands: [Show.self, Analyze.self, Forget.self],
        defaultSubcommand: Show.self
    )
}

extension Stats {
    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Print today / this week / all-time totals, WPM trend, streak, top apps and topics."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Range for totals, top apps and topics: today, week, month, year, all.")
        var range: InsightsRange = .week

        @Option(help: "Only count dictations on or after this local date (YYYY-MM-DD).")
        var since: String?

        @Option(help: "Only count dictations started in this app (bundle id).")
        var app: String?

        @Flag(help: "Print one JSON object instead of text.")
        var json = false

        @Flag(help: "Pretty-print JSON output.")
        var pretty = false

        func run() async throws {
            let paths = configOptions.paths
            let config = (try? configOptions.loadConfig()) ?? VoxConfig()
            let store = InsightsStore(paths: paths)
            // Same one-time backfill the app does on launch, so stats are
            // there even if the new app has not run yet.
            if config.insightsSettings.isEnabled {
                _ = try? store.backfillIfNeeded(
                    from: { (try? SessionHistory(paths: paths, limit: nil).entries()) ?? [] },
                    silenceTimeoutSeconds: config.recording.silenceTimeoutSeconds
                )
            }
            var sinceDate: Date?
            if let since {
                guard let parsed = Self.parseDay(since) else {
                    throw ValidationError("--since expects YYYY-MM-DD, got '\(since)'")
                }
                sinceDate = parsed
            }
            let rows = store.rows()
            let analyses = store.analyses()
            let report = InsightsAggregator.report(
                rows: rows, analyses: analyses, range: range, config: config.insightsSettings,
                since: sinceDate, bundleID: app, dailyDays: 14
            )
            if json {
                Stdout.write(try VoxJSON.string(report, pretty: pretty))
                return
            }
            Stdout.write(StatsText.render(report: report, rows: rows, bundleID: app))
        }

        static func parseDay(_ text: String) -> Date? {
            let parts = text.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3,
                let date = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
            else { return nil }
            // Calendar rolls 2026-13-01 over to 2027-01-01; reject instead.
            let check = Calendar.current.dateComponents([.year, .month, .day], from: date)
            guard check.year == parts[0], check.month == parts[1], check.day == parts[2] else { return nil }
            return date
        }
    }

    struct Analyze: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "analyze",
            abstract: "Run the LLM topic/summary pass now.",
            discussion: """
                Uses the same endpoint as modes (llm.*) unless insights.analysis_base_url / \
                insights.analysis_model override it. Transcripts are read from session \
                history; entries no longer there are skipped.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Analyze at most this many sessions.")
        var limit: Int?

        @Flag(help: "Re-analyze the most recent sessions (default 25, or --limit) even if already analyzed.")
        var reanalyze = false

        @Flag(help: "Only print what would be analyzed.")
        var dryRun = false

        @Flag(help: "Give a category to analysed sessions that have none from the current list, from their stored topic and summary only (no transcript is sent).")
        var recategorize = false

        func run() async throws {
            let paths = configOptions.paths
            let config: VoxConfig
            do {
                config = try configOptions.loadConfig()
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
            var llm = config.insightsAnalysisLLM
            if !dryRun {
                // Same rule as the app: only a model Ollama already has
                // loaded, or none loaded at all, so nothing is evicted.
                switch await InsightsAnalysisModelGate.choose(
                    candidates: config.insightsAnalysisCandidates, probe: OllamaPSProbe()
                ) {
                case .run(let chosen):
                    llm = chosen
                case .deferred(let reason):
                    Stderr.write("Not analyzing now: \(reason.summary). Try again later.")
                    return
                }
            }
            let store = InsightsStore(paths: paths)
            let analyzer = InsightsAnalyzer(
                store: store,
                llm: llm,
                config: config.insightsSettings,
                transcripts: { InsightsAnalyzer.transcripts(from: (try? SessionHistory(paths: paths, limit: nil).entries()) ?? []) }
            )
            if recategorize {
                let list = config.insightsSettings.categoryList
                let count = store.analyses().values.filter {
                    $0.status == .analyzed && $0.categorySource != .user
                        && $0.category.flatMap { InsightsCategories.match($0, in: list) } == nil
                }.count
                let destination = llm.keepsDataOnDevice ? "" : " (topics and summaries are sent to \(llm.destinationDescription))"
                if dryRun || count == 0 {
                    Stdout.write("\(count) session(s) to re-categorise with \(llm.model) @ \(llm.baseURL)\(destination)")
                    return
                }
                Stderr.write("Re-categorising \(count) session(s) from stored topics and summaries with \(llm.model)\(destination) …")
                do {
                    let outcome = try await analyzer.recategorize(limit: limit)
                    Stdout.write("\(outcome.analyzed) re-categorised, \(outcome.failed) left on keyword rules")
                } catch {
                    voxError(from: error).printToStderr()
                    throw voxExitCode(for: error)
                }
                return
            }
            let ids: [UUID]?
            if reanalyze {
                ids = Array(
                    store.rows()
                        .filter { InsightsAggregator.isAnalyzable($0, config: config.insightsSettings) }
                        .sorted { $0.startedAt > $1.startedAt }
                        .prefix(limit ?? 25)
                        .map(\.id)
                )
            } else {
                ids = nil
            }
            let count = ids?.count ?? analyzer.pendingIDs(limit: limit).count
            let destination = llm.keepsDataOnDevice ? "" : " (transcript text is sent to \(llm.destinationDescription))"
            if dryRun || count == 0 {
                Stdout.write("\(count) session(s) to analyze with \(llm.model) @ \(llm.baseURL)\(destination)")
                return
            }
            Stderr.write("Analyzing \(count) session(s) with \(llm.model) @ \(llm.baseURL)\(destination) …")
            do {
                let outcome = try await analyzer.run(ids: ids, limit: limit)
                await InsightsAnalyzer.reassertKeepAlive(llm, modeModels: config.llmModeEndpoints)
                var line = "\(outcome.analyzed) done, \(outcome.failed) failed"
                if outcome.retrying > 0 { line += ", \(outcome.retrying) will retry" }
                if outcome.skipped > 0 { line += ", \(outcome.skipped) skipped (transcript not in history)" }
                if outcome.keptPrevious > 0 { line += ", \(outcome.keptPrevious) re-analysis failed (previous result kept)" }
                Stdout.write(line)
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Forget: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "forget",
            abstract: "Delete Insights data. Session history is never touched.",
            discussion: "Exactly one of --all, --before or --app is required."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Flag(help: "Delete all Insights data (stats, categories, topics, summaries).")
        var all = false

        @Option(help: "Delete rows for dictations before this local date (YYYY-MM-DD).")
        var before: String?

        @Option(help: "Delete rows for dictations started in this app (bundle id).")
        var app: String?

        @Flag(help: "Only delete topics and summaries, keep the stats.")
        var summariesOnly = false

        @Flag(help: "Delete without asking (required when not run from a terminal).")
        var yes = false

        func validate() throws {
            let chosen = [all, before != nil, app != nil].filter { $0 }.count
            if summariesOnly && chosen == 0 { return }
            guard chosen == 1 else {
                throw ValidationError("Pass exactly one of --all, --before or --app (or --summaries-only alone).")
            }
        }

        /// What this run deletes, for the prompt.
        private var confirmation: DestructiveConfirmation {
            if summariesOnly { return .deleteSummaries }
            if all { return .deleteInsightsData }
            if let before { return .forgetBefore(before) }
            return .forgetApp(app ?? "this app")
        }

        func run() async throws {
            let store = InsightsStore(paths: configOptions.paths)
            try confirmDestructive(confirmation, yes: yes)
            if summariesOnly && !all && before == nil && app == nil {
                try store.forgetAnalyses()
                Stdout.write("Deleted all topics and summaries.")
                return
            }
            if all {
                if summariesOnly {
                    try store.forgetAnalyses()
                    Stdout.write("Deleted all topics and summaries.")
                } else {
                    try store.deleteAll()
                    _ = try? GoldStore(paths: configOptions.paths).forgetApp(bundleID: nil)
                    Stdout.write("Deleted all Insights data. Session history was not touched.")
                }
                return
            }
            let predicate: (InsightsRow) -> Bool
            if let before {
                guard let date = Show.parseDay(before) else {
                    throw ValidationError("--before expects YYYY-MM-DD")
                }
                predicate = { $0.startedAt < date }
            } else if let app {
                predicate = { $0.app?.bundleID?.caseInsensitiveCompare(app) == .orderedSame }
            } else {
                return
            }
            let count = store.rows().filter(predicate).count
            if summariesOnly {
                // Drop just the analyses for matching rows by rewriting with
                // only non-matching ids' analyses kept.
                let ids = Set(store.rows().filter(predicate).map(\.id))
                let keep = store.analyses().values.filter { !ids.contains($0.id) }
                try store.forgetAnalyses()
                for record in keep { try store.appendAnalysis(record) }
                Stdout.write("Deleted topics and summaries for \(count) session(s).")
            } else {
                try store.forget(where: predicate)
                Stdout.write("Deleted \(count) session(s) from Insights.")
                // Ideal outputs keep their text, but no longer say the app.
                if let app { _ = try? GoldStore(paths: configOptions.paths).forgetApp(bundleID: app) }
            }
        }
    }
}

/// The text layout of `vox stats`.
enum StatsText {
    static func render(report: InsightsReport, rows: [InsightsRow], bundleID: String?) -> String {
        var lines: [String] = []
        let scope = bundleID.map { " · \($0)" } ?? ""
        let sinceText = report.since.map { " since \($0)" } ?? ""
        lines.append("Vox stats · \(report.range.title.lowercased())\(sinceText)\(scope) · \(report.totals.sessions) sessions · local only")
        lines.append("")

        let columns = [report.today, report.week, report.allTime]
        func row(_ label: String, _ value: (InsightsTotals) -> String) -> String {
            label.padding(toLength: 12, withPad: " ", startingAt: 0)
                + columns.map { pad(value($0), 11) }.joined(separator: " ")
        }
        lines.append("".padding(toLength: 12, withPad: " ", startingAt: 0) + ["Today", "This week", "All time"].map { pad($0, 11) }.joined(separator: " "))
        lines.append(row("Words") { number($0.words) })
        lines.append(row("Sessions") { number($0.sessions) })
        lines.append(row("Speaking") { duration(ms: $0.speakingMs) })
        lines.append(row("Avg WPM") { $0.avgWpm.map { number(Int($0.rounded())) } ?? "–" })
        lines.append(row("Fillers") { number($0.fillers) })
        lines.append("")

        let wpms = report.daily.map(\.wpm)
        let firstHalf = average(wpms.prefix(7)), secondHalf = average(wpms.suffix(7))
        var trend = ""
        if let a = firstHalf, let b = secondHalf, a > 0 {
            let change = ((b - a) / a * 100).rounded()
            trend = String(format: "  %d → %d (%@%d%%)", Int(a.rounded()), Int(b.rounded()), change < 0 ? "" : "+", Int(change))
        }
        lines.append("WPM, last 14 days  " + sparkline(wpms) + trend)
        let streak = report.streak
        var best = "best \(streak.best)"
        if let start = streak.bestStart, let end = streak.bestEnd, streak.best > 1 { best += ", \(start) – \(end)" }
        lines.append("Streak             \(streak.current) \(streak.current == 1 ? "day" : "days")  (\(best))")
        let typing = report.typing
        if let ratio = typing.ratio {
            let label = typing.isAverage ? "average typing, \(typing.typingWpm) WPM" : "your typing, \(typing.typingWpm) WPM"
            lines.append(String(format: "vs typing          ≈ %.1f× (%@)", ratio, label))
        }
        lines.append("")

        let rangeLabel = report.range.title.lowercased()
        lines.append("Top apps (\(rangeLabel))")
        if report.topApps.isEmpty {
            lines.append("  none recorded (popover dictations and older sessions have no app)")
        }
        let maxShare = report.topApps.map(\.share).max() ?? 1
        for app in report.topApps {
            let bar = String(repeating: "█", count: max(1, Int((app.share / maxShare * 16).rounded())))
            lines.append("  " + app.name.padding(toLength: 14, withPad: " ", startingAt: 0) + pad(number(app.sessions), 6)
                + "  " + bar.padding(toLength: 17, withPad: " ", startingAt: 0) + pad("\(Int((app.share * 100).rounded()))%", 4))
        }
        lines.append("")
        lines.append("Top categories (\(rangeLabel), LLM)")
        if report.topCategories.isEmpty {
            lines.append("  none yet (LLM analysis is opt-in: Settings → Insights → Privacy & data, or `vox stats analyze`)")
        }
        for category in report.topCategories {
            let topics = category.topics.prefix(3).map(\.topic).joined(separator: ", ")
            lines.append("  " + category.category.padding(toLength: 22, withPad: " ", startingAt: 0) + pad(number(category.sessions), 5)
                + (topics.isEmpty ? "" : "  " + topics))
        }
        let analysis = report.analysis
        if analysis.pending > 0 { lines.append("  \(analysis.pending) not yet analyzed") }
        if analysis.categoryFromRules > 0 {
            lines.append("  \(analysis.categoryFromRules) sorted by keyword rules (`vox stats analyze --recategorize` asks the LLM)")
        }
        func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }
        if let missRate = analysis.categoryMissRate {
            lines.append("  category moves: you moved \(analysis.categoryMoved) of \(analysis.modelCategorized) the LLM categorised (\(percent(missRate)) missed)")
        }
        if let agreement = analysis.categoryAgreement {
            lines.append("  category agreement: keyword rules match the LLM on \(analysis.categoryAgreed)/\(analysis.categoryCompared) (\(percent(agreement)))")
        }
        return lines.joined(separator: "\n")
    }

    static func sparkline(_ values: [Double?]) -> String {
        let blocks = Array("▁▂▃▄▅▆▇█")
        let present = values.compactMap { $0 }
        guard let low = present.min(), let high = present.max() else { return String(repeating: "·", count: values.count) }
        return String(values.map { value -> Character in
            guard let value else { return "·" }
            guard high > low else { return blocks[3] }
            return blocks[Int(((value - low) / (high - low) * Double(blocks.count - 1)).rounded())]
        })
    }

    static func average<S: Sequence>(_ values: S) -> Double? where S.Element == Double? {
        let present = values.compactMap { $0 }
        return present.isEmpty ? nil : present.reduce(0, +) / Double(present.count)
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
    }

    static func number(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func duration(ms: Int) -> String {
        let seconds = ms / 1000
        if seconds >= 3600 { return "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}
