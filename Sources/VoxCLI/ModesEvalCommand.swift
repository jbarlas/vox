import ArgumentParser
import Foundation
import VoxKit

extension Modes {
    struct Eval: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Re-run a mode over recent dictations against several local models.",
            discussion: """
                Takes the raw transcripts of the last N successful dictations in the \
                session history, runs the mode on each with every --models model, and \
                writes a side-by-side HTML report (plus JSON) with latency, word-count \
                ratio and guard flags. Only a model on this Mac is allowed (Ollama, LM \
                Studio, or llm.on_device_endpoints; a loopback proxy such as LiteLLM can \
                forward): the report and every request contain real transcripts. The report is \
                written under the Vox support directory unless --out says otherwise.

                --suite backtracking runs a built-in synthetic regression suite instead of \
                your history: ~40 invented dictations with self-corrections (coding, \
                messages, numbers and dates, abandoned ideas, lists, questions, several \
                corrections) and with none (content that must survive untouched). Each \
                output is scored "correction resolved" (no abandoned phrase left) and \
                "content kept" (every phrase that must survive did), with a per-category \
                breakdown. It never reads the session history.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Mode to evaluate.")
        var mode: String = "smooth"

        @Option(help: "Use this file's contents as the system prompt instead of the mode's.")
        var promptFile: String?

        @Option(help: "Comma-separated model names. Default: the mode's own model.")
        var models: String?

        @Option(help: "How many of the most recent dictations to use (default 10).")
        var last: Int?

        @Option(help: "Comma-separated session ids to evaluate instead of --last.")
        var ids: String?

        @Option(help: "Run a built-in synthetic suite instead of your history: backtracking.")
        var suite: String?

        @Flag(help: "Send the vocabulary glossary a dictation would get (hand-added plus seeded terms), to measure its effect.")
        var vocab = false

        @Option(help: "With --suite: only these comma-separated categories.")
        var category: String?

        @Option(help: "Report directory. Default: <support dir>/evals/<mode>-<timestamp>.")
        var out: String?

        @Option(help: "Per-request timeout in seconds (large models can be slow to load).")
        var timeout: Double = 300

        @Flag(help: "Skip the untimed warm-up request that loads each model first.")
        var noWarmup = false

        @Flag(help: "Measure each model's cold first call (unload it via Ollama, then time one request) and warm first call.")
        var cold = false

        @Option(help: "Ollama keep_alive sent with the warm-up (e.g. 30m, -1). Overrides llm.keep_alive.")
        var keepAlive: String?

        @Option(help: "Cap max_tokens at this multiple of the input's tokens. Overrides llm.output_token_factor.")
        var maxTokensFactor: Double?

        @Flag(help: "Send reasoning_effort: none (no thinking). Overrides llm.disable_thinking.")
        var noThink = false

        func run() async throws {
            do {
                try await execute()
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }

        private func execute() async throws {
            let config = try configOptions.loadConfig()
            guard var definition = config.mode(named: mode) else {
                throw VoxError.config("Unknown mode '\(mode)'")
            }
            guard definition.kind == .llm else {
                throw VoxError.config("Mode '\(definition.name)' is not an llm mode")
            }
            if let promptFile {
                let url = URL(fileURLWithPath: (promptFile as NSString).expandingTildeInPath)
                definition.prompt = try String(contentsOf: url, encoding: .utf8)
            }
            var llm = config.llm
            llm.timeoutSeconds = timeout
            if let keepAlive { llm.keepAlive = keepAlive }
            if let maxTokensFactor { llm.outputTokenFactor = maxTokensFactor }
            if noThink { llm.disableThinking = true }
            let effective = llm.effective(for: definition)
            let modelNames = (models ?? effective.model)
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            // History runs send real transcripts, so only to a model on this
            // Mac: a loopback proxy (LiteLLM on :4000) can forward them to a
            // cloud provider, and an Ollama cloud model runs on ollama.com.
            // Every model is checked, not just the mode's. The suite is
            // invented text and may go anywhere the mode already does.
            if suite == nil {
                for name in modelNames {
                    var checked = effective
                    checked.model = name
                    guard !checked.keepsDataOnDevice else { continue }
                    throw VoxError.config(
                        "vox modes eval only runs your dictations against a model on this Mac",
                        detail: "\(name) via \(effective.baseURL) goes to \(checked.destinationDescription), and the eval sends real transcripts. "
                            + "Point the mode at Ollama (http://127.0.0.1:11434/v1) with a local model, or run `vox config set llm.on_device_endpoints <url>` "
                            + "if this endpoint never forwards. --suite runs on invented text and is allowed."
                    )
                }
            }
            let items = try selectItems(paths: configOptions.paths)
            Stderr.write("Evaluating '\(definition.name)' on \(items.count) \(suite == nil ? "dictations" : "suite cases") × \(modelNames.count) models via \(effective.baseURL)")

            let runner = ModeRunner(llmConfig: llm)
            let vocabulary = vocab
                ? VocabularyEntry.merge(
                    user: config.vocabulary, corpus: CorpusVocabularyStore(paths: configOptions.paths).loadForInference()
                )
                : []
            if vocab { Stderr.write("With vocabulary: \(vocabulary.count) terms (each request gets only the ones it sounds like)") }
            let outputGuard = definition.effectiveOutputGuard ?? .default
            var candidates: [[ModeEval.Candidate]] = Array(repeating: [], count: items.count)
            var startup: [String: ModeEval.Startup] = [:]
            let probe = items[0].raw
            for model in modelNames {
                var candidate = definition
                candidate.model = model
                if cold {
                    // Unload every candidate so another resident model can't
                    // make this one's load look faster than it is.
                    for other in modelNames { await OllamaControl.unload(config: llm.effective(for: candidate), model: other) }
                    let coldMs = await timedRun(runner, probe, candidate)
                    let warmMs = await timedRun(runner, probe, candidate)
                    startup[model] = ModeEval.Startup(coldMs: coldMs, warmMs: warmMs)
                    Stderr.write("[\(model)] cold first call \(coldMs.map(ModeEval.seconds) ?? "failed"), warm \(warmMs.map(ModeEval.seconds) ?? "failed")")
                } else if !noWarmup {
                    Stderr.write("[\(model)] warming up…")
                    await OllamaControl.preload(config: llm.effective(for: candidate), model: model)
                    _ = try? await runner.run(transcript: "um testing one two three", mode: candidate, applyOutputGuard: false)
                }
                for (index, item) in items.enumerated() {
                    let raw = item.raw
                    let entry = item.entry
                    let clock = Date()
                    do {
                        // The same seeded-term opt-in a dictation gets, so
                        // --vocab tests the glossary the mode really sees.
                        let result = try await runner.run(
                            transcript: raw, mode: candidate, vocabulary: vocabulary,
                            seededToRemote: config.sendsSeededVocabToRemoteLLM, applyOutputGuard: false
                        )
                        let latency = Int(Date().timeIntervalSince(clock) * 1000)
                        let check = ModeOutputCheck.evaluate(raw: raw, output: result.text, guard: outputGuard)
                        var candidate = ModeEval.Candidate(
                            model: model, output: result.text, error: nil, latencyMs: latency,
                            wordRatio: ModeOutputCheck.ratio(raw: raw, output: result.text), check: check.summary,
                            endToEndMs: entry?.timings.map { $0.transcribeMs + latency }
                        )
                        var verdict = ""
                        if let testCase = item.testCase {
                            candidate.applyScore(
                                BacktrackingSuite.score(testCase, output: result.text), checksDrop: !testCase.drop.isEmpty
                            )
                            verdict = " " + (candidate.suitePassed == true ? "pass" : "FAIL") + (candidate.scoreNote.map { " (\($0))" } ?? "")
                        }
                        candidates[index].append(candidate)
                        Stderr.write("[\(model)] \(index + 1)/\(items.count) \(item.label) \(ModeEval.seconds(latency)) \(check.summary)\(verdict)")
                    } catch {
                        let latency = Int(Date().timeIntervalSince(clock) * 1000)
                        let message = voxError(from: error).message
                        var candidate = ModeEval.Candidate(
                            model: model, output: nil, error: message, latencyMs: latency, wordRatio: nil, check: "error"
                        )
                        if let testCase = item.testCase {
                            candidate.resolved = testCase.drop.isEmpty ? nil : false
                            candidate.contentKept = false
                        }
                        candidates[index].append(candidate)
                        Stderr.write("[\(model)] \(index + 1)/\(items.count) \(item.label) error: \(message)")
                    }
                }
            }

            let generatedAt = Date()
            let rows = items.enumerated().map { index, item in
                if let entry = item.entry {
                    return ModeEval.Row(
                        entryID: entry.id, createdAt: entry.startedAt ?? entry.createdAt,
                        audioDurationMs: entry.audioDurationMs, raw: item.raw,
                        current: entry.transcript, currentMode: entry.mode, candidates: candidates[index]
                    )
                }
                var row = ModeEval.Row(
                    entryID: UUID(), createdAt: generatedAt, audioDurationMs: nil, raw: item.raw,
                    current: item.testCase?.expected ?? "", currentMode: "expected", candidates: candidates[index]
                )
                row.caseID = item.testCase?.id
                row.category = item.testCase?.category
                return row
            }
            let report = ModeEval.Report(
                mode: definition.name, prompt: definition.prompt ?? "", endpoint: effective.baseURL,
                generatedAt: generatedAt, rows: rows, startup: startup,
                settings: "keep_alive=\(llm.keepAlive ?? "default") · token factor=\(llm.outputTokenFactor.map { String($0) } ?? "none")"
                    + " · thinking=\(llm.disableThinking == true ? "off" : "model default") · timeout=\(Int(timeout))s"
            )
            let directory = try outputDirectory(
                paths: configOptions.paths, mode: suite.map { "\(definition.name)-\($0)" } ?? definition.name
            )
            try ModeEval.html(report).write(to: directory.appendingPathComponent("report.html"), atomically: true, encoding: .utf8)
            try VoxJSON.encoder(pretty: true).encode(report).write(to: directory.appendingPathComponent("report.json"))

            Stdout.write(report.settings ?? "")
            Stdout.write("model                         runs  err  flag  mode p50/p95    stop→text p50/p95   cold/warm 1st   words")
            for summary in report.summaries {
                let mode = "\(ModeEval.seconds(summary.p50LatencyMs))/\(ModeEval.seconds(summary.p95LatencyMs))"
                let e2e = "\(summary.p50EndToEndMs.map(ModeEval.seconds) ?? "—")/\(summary.p95EndToEndMs.map(ModeEval.seconds) ?? "—")"
                let first = "\(summary.startup?.coldMs.map(ModeEval.seconds) ?? "—")/\(summary.startup?.warmMs.map(ModeEval.seconds) ?? "—")"
                Stdout.write(
                    summary.model.padding(toLength: 30, withPad: " ", startingAt: 0)
                        + "\(pad(summary.runs, 4)) \(pad(summary.errors, 4)) \(pad(summary.flagged, 5))  "
                        + mode.padding(toLength: 16, withPad: " ", startingAt: 0)
                        + e2e.padding(toLength: 20, withPad: " ", startingAt: 0)
                        + first.padding(toLength: 16, withPad: " ", startingAt: 0)
                        + String(format: "%3.0f%%", summary.meanWordRatio * 100)
                )
            }
            if suite != nil {
                Stdout.write("")
                Stdout.write("model                         passed   correction resolved   content kept")
                for summary in report.summaries {
                    Stdout.write(
                        summary.model.padding(toLength: 30, withPad: " ", startingAt: 0)
                            + "\(summary.passed ?? 0)/\(summary.runs)".padding(toLength: 9, withPad: " ", startingAt: 0)
                            + "\(summary.resolved ?? 0)/\(summary.resolvable ?? 0)".padding(toLength: 22, withPad: " ", startingAt: 0)
                            + "\(summary.contentKept ?? 0)/\(summary.runs)"
                    )
                }
                let scores = ModeEval.categoryScores(report)
                var seen: [String] = []
                for score in scores where !seen.contains(score.category) { seen.append(score.category) }
                Stdout.write("")
                Stdout.write("category      " + report.summaries.map { $0.model.padding(toLength: 22, withPad: " ", startingAt: 0) }.joined())
                for category in seen {
                    Stdout.write(
                        category.padding(toLength: 14, withPad: " ", startingAt: 0)
                            + scores.filter { $0.category == category }
                                .map { "\($0.passed)/\($0.total)".padding(toLength: 22, withPad: " ", startingAt: 0) }.joined()
                    )
                }
            }
            Stdout.write("Report: \(directory.appendingPathComponent("report.html").path)")
        }

        private func pad(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: " ", count: max(0, width - text.count)) + text
        }

        private func timedRun(_ runner: ModeRunner, _ transcript: String, _ mode: ModeDefinition) async -> Int? {
            let clock = Date()
            guard (try? await runner.run(transcript: transcript, mode: mode, applyOutputGuard: false)) != nil else { return nil }
            return Int(Date().timeIntervalSince(clock) * 1000)
        }

        private struct Item {
            var raw: String
            var entry: SessionEntry?
            var testCase: BacktrackingSuite.Case?
            var label: String { testCase?.id ?? "" }
        }

        private func selectItems(paths: VoxPaths) throws -> [Item] {
            if let suite {
                guard suite.lowercased() == "backtracking" else {
                    throw VoxError.config("Unknown suite '\(suite)'", detail: "Available: backtracking")
                }
                if ids != nil || last != nil {
                    throw VoxError.config("--ids and --last select dictations from your history; --suite doesn't use them")
                }
                var cases = BacktrackingSuite.cases
                if let category {
                    let wanted = category.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    let unknown = wanted.filter { !BacktrackingSuite.categories.contains($0) }
                    guard unknown.isEmpty, !wanted.isEmpty else {
                        throw VoxError.config(
                            "Unknown suite category '\(unknown.joined(separator: ", "))'",
                            detail: "Categories: \(BacktrackingSuite.categories.joined(separator: ", "))"
                        )
                    }
                    cases = cases.filter { wanted.contains($0.category) }
                }
                return cases.map { Item(raw: $0.input, entry: nil, testCase: $0) }
            }
            if category != nil { throw VoxError.config("--category needs --suite") }
            let entries = try selectEntries(paths: paths)
            guard !entries.isEmpty else {
                throw VoxError.config("No successful dictations with a transcript in the session history")
            }
            return entries.map { Item(raw: $0.rawTranscript ?? $0.transcript, entry: $0, testCase: nil) }
        }

        private func selectEntries(paths: VoxPaths) throws -> [SessionEntry] {
            // Unlimited: reading must never trim the file.
            let all = try SessionHistory(paths: paths, limit: nil).entries()
            let usable = all.filter { entry in
                entry.success != false
                    && !(entry.rawTranscript ?? entry.transcript).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if let ids {
                let wanted = Set(ids.split(separator: ",").compactMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespaces)) })
                return usable.filter { wanted.contains($0.id) }
            }
            let newestFirst = usable.sorted { ($0.startedAt ?? $0.createdAt) > ($1.startedAt ?? $1.createdAt) }
            return Array(newestFirst.prefix(max(1, last ?? 10)))
        }

        private func outputDirectory(paths: VoxPaths, mode: String) throws -> URL {
            let directory: URL
            if let out {
                directory = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
            } else {
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                directory = paths.supportDirectory.appendingPathComponent("evals/\(mode)-\(stamp)")
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
    }
}
