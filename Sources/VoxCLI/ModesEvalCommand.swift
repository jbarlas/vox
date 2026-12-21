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
                ratio and guard flags. Only a loopback (localhost) endpoint is allowed: \
                the report and every request contain real transcripts. The report is \
                written under the Vox support directory unless --out says otherwise.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Mode to evaluate.")
        var mode: String = "smooth"

        @Option(help: "Use this file's contents as the system prompt instead of the mode's.")
        var promptFile: String?

        @Option(help: "Comma-separated model names. Default: the mode's own model.")
        var models: String?

        @Option(help: "How many of the most recent dictations to use.")
        var last: Int = 10

        @Option(help: "Comma-separated session ids to evaluate instead of --last.")
        var ids: String?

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
            guard let host = URL(string: effective.baseURL)?.host, LLMConfig.isLoopback(host) else {
                throw VoxError.config(
                    "vox modes eval only runs against a localhost endpoint",
                    detail: "\(effective.baseURL) is not loopback; the eval sends real transcripts."
                )
            }
            let modelNames = (models ?? effective.model)
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

            let entries = try selectEntries(paths: configOptions.paths)
            guard !entries.isEmpty else {
                throw VoxError.config("No successful dictations with a transcript in the session history")
            }
            Stderr.write("Evaluating '\(definition.name)' on \(entries.count) dictations × \(modelNames.count) models via \(effective.baseURL)")

            let runner = ModeRunner(llmConfig: llm)
            let outputGuard = definition.effectiveOutputGuard ?? .default
            var candidates: [[ModeEval.Candidate]] = Array(repeating: [], count: entries.count)
            var startup: [String: ModeEval.Startup] = [:]
            let probe = entries[0].rawTranscript ?? entries[0].transcript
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
                for (index, entry) in entries.enumerated() {
                    let raw = entry.rawTranscript ?? entry.transcript
                    let clock = Date()
                    do {
                        let result = try await runner.run(transcript: raw, mode: candidate, applyOutputGuard: false)
                        let latency = Int(Date().timeIntervalSince(clock) * 1000)
                        let check = ModeOutputCheck.evaluate(raw: raw, output: result.text, guard: outputGuard)
                        candidates[index].append(ModeEval.Candidate(
                            model: model, output: result.text, error: nil, latencyMs: latency,
                            wordRatio: ModeOutputCheck.ratio(raw: raw, output: result.text), check: check.summary,
                            endToEndMs: entry.timings.map { $0.transcribeMs + latency }
                        ))
                        Stderr.write("[\(model)] \(index + 1)/\(entries.count) \(ModeEval.seconds(latency)) \(check.summary)")
                    } catch {
                        let latency = Int(Date().timeIntervalSince(clock) * 1000)
                        let message = voxError(from: error).message
                        candidates[index].append(ModeEval.Candidate(
                            model: model, output: nil, error: message, latencyMs: latency, wordRatio: nil, check: "error"
                        ))
                        Stderr.write("[\(model)] \(index + 1)/\(entries.count) error: \(message)")
                    }
                }
            }

            let rows = entries.enumerated().map { index, entry in
                ModeEval.Row(
                    entryID: entry.id, createdAt: entry.startedAt ?? entry.createdAt,
                    audioDurationMs: entry.audioDurationMs, raw: entry.rawTranscript ?? entry.transcript,
                    current: entry.transcript, currentMode: entry.mode, candidates: candidates[index]
                )
            }
            let report = ModeEval.Report(
                mode: definition.name, prompt: definition.prompt ?? "", endpoint: effective.baseURL,
                generatedAt: Date(), rows: rows, startup: startup,
                settings: "keep_alive=\(llm.keepAlive ?? "default") · token factor=\(llm.outputTokenFactor.map { String($0) } ?? "none")"
                    + " · thinking=\(llm.disableThinking == true ? "off" : "model default") · timeout=\(Int(timeout))s"
            )
            let directory = try outputDirectory(paths: configOptions.paths, mode: definition.name)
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
            return Array(newestFirst.prefix(max(1, last)))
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
