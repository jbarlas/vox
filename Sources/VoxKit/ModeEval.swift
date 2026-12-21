import Foundation

/// Data and rendering for `vox modes eval`: re-running a mode over past raw
/// transcripts against several local models and comparing the outputs side
/// by side. The report holds real transcripts, so it is only ever written
/// under the Vox support directory, never into the repository.
public enum ModeEval {
    public struct Candidate: Codable, Sendable, Equatable {
        public var model: String
        public var output: String?
        public var error: String?
        public var latencyMs: Int
        public var wordRatio: Double?
        /// `ModeOutputCheck.summary`; "ok" when the guard passed.
        public var check: String
        /// The dictation's recorded transcription time plus `latencyMs`:
        /// roughly how long the user would wait after they stop talking.
        public var endToEndMs: Int?

        public init(
            model: String, output: String?, error: String?, latencyMs: Int, wordRatio: Double?, check: String,
            endToEndMs: Int? = nil
        ) {
            self.model = model
            self.output = output
            self.error = error
            self.latencyMs = latencyMs
            self.wordRatio = wordRatio
            self.check = check
            self.endToEndMs = endToEndMs
        }

        public var flagged: Bool { error != nil || check != "ok" }
    }

    public struct Row: Codable, Sendable, Equatable {
        public var entryID: UUID
        public var createdAt: Date
        public var audioDurationMs: Int?
        public var raw: String
        /// What was delivered at the time, and with which mode.
        public var current: String
        public var currentMode: String
        public var candidates: [Candidate]

        public init(
            entryID: UUID, createdAt: Date, audioDurationMs: Int?, raw: String,
            current: String, currentMode: String, candidates: [Candidate]
        ) {
            self.entryID = entryID
            self.createdAt = createdAt
            self.audioDurationMs = audioDurationMs
            self.raw = raw
            self.current = current
            self.currentMode = currentMode
            self.candidates = candidates
        }
    }

    public struct ModelSummary: Codable, Sendable, Equatable {
        public var model: String
        public var runs: Int
        public var errors: Int
        public var flagged: Int
        public var p50LatencyMs: Int
        public var p95LatencyMs: Int
        public var p50EndToEndMs: Int?
        public var p95EndToEndMs: Int?
        public var meanWordRatio: Double
        public var startup: Startup?
    }

    /// First-call cost: `coldMs` is a real request right after the model
    /// was unloaded (load + generate); `warmMs` is the same request again
    /// with the model resident.
    public struct Startup: Codable, Sendable, Equatable {
        public var coldMs: Int?
        public var warmMs: Int?

        public init(coldMs: Int?, warmMs: Int?) {
            self.coldMs = coldMs
            self.warmMs = warmMs
        }
    }

    public struct Report: Codable, Sendable, Equatable {
        public var mode: String
        public var prompt: String
        public var endpoint: String
        public var generatedAt: Date
        public var rows: [Row]
        public var summaries: [ModelSummary]
        /// The request options this run used (keep_alive, token factor, …).
        public var settings: String?

        public init(
            mode: String, prompt: String, endpoint: String, generatedAt: Date, rows: [Row],
            startup: [String: Startup] = [:], settings: String? = nil
        ) {
            self.settings = settings
            self.mode = mode
            self.prompt = prompt
            self.endpoint = endpoint
            self.generatedAt = generatedAt
            self.rows = rows
            let models = rows.first?.candidates.map(\.model) ?? []
            self.summaries = models.map { model in
                var summary = ModeEval.summarize(model: model, candidates: rows.compactMap { row in
                    row.candidates.first { $0.model == model }
                })
                summary.startup = startup[model]
                return summary
            }
        }
    }

    /// Nearest-rank percentile; `p` in 0...100.
    public static func percentile(_ values: [Int], _ p: Double) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = Int((p / 100 * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    public static func summarize(model: String, candidates: [Candidate]) -> ModelSummary {
        let succeeded = candidates.filter { $0.error == nil }
        let latencies = succeeded.map(\.latencyMs)
        let ratios = succeeded.compactMap(\.wordRatio)
        let endToEnd = succeeded.compactMap(\.endToEndMs)
        return ModelSummary(
            model: model,
            runs: candidates.count,
            errors: candidates.count - succeeded.count,
            flagged: candidates.filter(\.flagged).count,
            p50LatencyMs: percentile(latencies, 50),
            p95LatencyMs: percentile(latencies, 95),
            p50EndToEndMs: endToEnd.isEmpty ? nil : percentile(endToEnd, 50),
            p95EndToEndMs: endToEnd.isEmpty ? nil : percentile(endToEnd, 95),
            meanWordRatio: ratios.isEmpty ? 0 : ratios.reduce(0, +) / Double(ratios.count),
            startup: nil
        )
    }

    // MARK: - HTML

    public static func html(_ report: Report) -> String {
        let formatter = ISO8601DateFormatter()
        var out = """
            <!DOCTYPE html><html><head><meta charset="utf-8">
            <title>vox modes eval — \(escape(report.mode))</title>
            <style>
            body{font:13px -apple-system,system-ui,sans-serif;margin:24px;color:#1d1d1f}
            table{border-collapse:collapse;width:100%;margin-bottom:28px}
            th,td{border:1px solid #d2d2d7;padding:8px;vertical-align:top;text-align:left}
            th{background:#f5f5f7} td.text{white-space:pre-wrap;min-width:220px}
            .flag{background:#fff1f0} .meta{color:#6e6e73;font-size:11px;margin-top:6px}
            h2{font-size:14px;margin:24px 0 8px}
            details pre{white-space:pre-wrap;background:#f5f5f7;padding:12px}
            </style></head><body>
            <h1>Mode “\(escape(report.mode))”</h1>
            <p>\(escape(report.endpoint)) · \(formatter.string(from: report.generatedAt)) · \(report.rows.count) dictations.
            Flagged: error, word ratio outside the guard, or output that reads as an answer.</p>
            <details><summary>Prompt</summary><pre>\(escape(report.prompt))</pre></details>
            <h2>Summary</h2>
            <p>\(escape(report.settings ?? ""))</p>
            <table><tr><th>Model</th><th>Runs</th><th>Errors</th><th>Flagged</th><th>Mode p50</th><th>Mode p95</th>
            <th>Stop→text p50</th><th>Stop→text p95</th><th>Cold first call</th><th>Warm first call</th><th>Mean word ratio</th></tr>
            """
        for summary in report.summaries {
            out += "<tr><td>\(escape(summary.model))</td><td>\(summary.runs)</td><td>\(summary.errors)</td>"
                + "<td>\(summary.flagged)</td><td>\(seconds(summary.p50LatencyMs))</td>"
                + "<td>\(seconds(summary.p95LatencyMs))</td>"
                + "<td>\(summary.p50EndToEndMs.map(seconds) ?? "—")</td><td>\(summary.p95EndToEndMs.map(seconds) ?? "—")</td>"
                + "<td>\(summary.startup?.coldMs.map(seconds) ?? "—")</td><td>\(summary.startup?.warmMs.map(seconds) ?? "—")</td>"
                + "<td>\(String(format: "%.0f%%", summary.meanWordRatio * 100))</td></tr>"
        }
        out += "</table>"
        for row in report.rows {
            let audio = row.audioDurationMs.map { " · \(seconds($0)) audio" } ?? ""
            out += "<h2>\(formatter.string(from: row.createdAt))\(audio) · \(row.entryID.uuidString)</h2><table><tr>"
            out += "<th>Raw (\(ModeOutputCheck.wordCount(row.raw)) words)</th>"
            out += "<th>Delivered (\(escape(row.currentMode)))</th>"
            for candidate in row.candidates { out += "<th>\(escape(candidate.model))</th>" }
            out += "</tr><tr><td class=\"text\">\(escape(row.raw))</td><td class=\"text\">\(escape(row.current))</td>"
            for candidate in row.candidates {
                let ratio = candidate.wordRatio.map { String(format: "%.0f%% words", $0 * 100) } ?? "—"
                let body = candidate.output.map(escape) ?? "<em>\(escape(candidate.error ?? "no output"))</em>"
                out += "<td class=\"text\(candidate.flagged ? " flag" : "")\">\(body)"
                    + "<div class=\"meta\">\(seconds(candidate.latencyMs)) · \(ratio) · \(escape(candidate.check))</div></td>"
            }
            out += "</tr></table>"
        }
        return out + "</body></html>\n"
    }

    public static func seconds(_ ms: Int) -> String {
        String(format: "%.1fs", Double(ms) / 1000)
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
