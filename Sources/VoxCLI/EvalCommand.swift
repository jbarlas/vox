import ArgumentParser
import Foundation
import VoxCore
import VoxKit

/// `vox eval`: the evaluation engine. Scores each mode's candidates (model ×
/// prompt version) against your ideal outputs (`vox gold`) and recommends;
/// it never changes a mode's model or prompt.
struct EvalCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "eval",
        abstract: "Compare models and prompt versions against your ideal outputs.",
        discussion: """
            Each LLM mode with saved ideals (vox gold) is a candidate as configured today. Add others \
            with `vox eval candidate add --mode smooth --model <name>` or a saved prompt version \
            (`vox eval prompt add`). The Vox app runs candidates in deep idle (screen locked or 20 \
            minutes away, on power; evaluation.schedule); `vox eval run` runs now but only on models \
            Ollama already has loaded, so it never unloads the one you dictate with. Everything stays \
            on this Mac: a candidate on another endpoint is skipped.
            """,
        subcommands: [Status.self, Run.self, Compare.self, CandidateCommand.self, PromptCommand.self, Reset.self],
        defaultSubcommand: Status.self
    )

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Scores per candidate, and what the engine recommends.")

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Only this mode.")
        var mode: String?

        func run() throws {
            do {
                let paths = configOptions.paths
                let config = try configOptions.loadConfig()
                let cases = try GoldStore(paths: paths).load()
                let engine = EvalEngine(paths: paths, config: config)
                var (candidates, problems) = engine.candidates(cases: cases)
                if let mode { candidates = candidates.filter { $0.mode.name == mode } }
                for problem in problems { Stderr.write("Note: \(problem)") }
                guard !cases.isEmpty else {
                    Stderr.write("No ideal outputs yet. Mark some in History (or `vox gold add last`), then run `vox eval run`.")
                    return
                }
                let outputs = EvalResultsStore(paths: paths).allOutputs()
                let summaries = EvalSummaries.summarize(
                    candidates: candidates, cases: cases, outputs: outputs, fingerprint: engine.fingerprints()
                )
                Stdout.write("Corpus \(GoldStore.version(of: cases)) · \(cases.count) ideal\(cases.count == 1 ? "" : "s") · schedule \(config.evaluation?.effectiveSchedule.rawValue ?? "while_away")")
                Stdout.write("")
                Stdout.write("candidate                                     scored  similarity  errors/10  p50")
                for summary in summaries {
                    let title = (summary.candidate.isLive ? "● " : "  ") + "\(summary.candidate.mode.name) · \(summary.candidate.title)"
                    Stdout.write(
                        title.padding(toLength: 46, withPad: " ", startingAt: 0)
                            + "\(summary.scored)/\(summary.cases)".padding(toLength: 8, withPad: " ", startingAt: 0)
                            + (summary.meanSimilarity.map { String(format: "%5.1f%%", $0 * 100) } ?? "    —").padding(toLength: 12, withPad: " ", startingAt: 0)
                            + (summary.errorsPer10.map { String(format: "%5.1f", $0) } ?? "    —").padding(toLength: 11, withPad: " ", startingAt: 0)
                            + (summary.p50LatencyMs.map(ModeEval.seconds) ?? "—")
                    )
                }
                Stdout.write("● what the mode uses now")
                Stdout.write("")
                for recommendation in EvalRecommender.recommend(summaries) {
                    Stdout.write(recommendation.message)
                }
                let picks = PickStore(paths: paths).picks()
                if !picks.isEmpty {
                    let titles = Dictionary(candidates.map { ($0.key, "\($0.mode.name) · \($0.title)") }, uniquingKeysWith: { a, _ in a })
                    Stdout.write("")
                    Stdout.write("Your blind picks (\(picks.count)): win rate, 95% interval")
                    for standing in CompareRanking.standings(picks, keys: candidates.map(\.key)) where standing.picks > 0 {
                        Stdout.write(
                            "  " + (titles[standing.key] ?? standing.key).padding(toLength: 44, withPad: " ", startingAt: 0)
                                + String(format: "%3.0f%%  (%2.0f–%3.0f%%)  %d–%d–%d", standing.winRate * 100, standing.low * 100,
                                    standing.high * 100, standing.wins, standing.losses, standing.ties)
                        )
                    }
                }
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run candidates on ideals they have no current score for.",
            discussion: """
                Only models Ollama already has loaded (or an empty Ollama) run, so this never \
                unloads the model you dictate with. Others wait for the app's deep-idle runs.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Only this mode.")
        var mode: String?

        @Flag(help: "Score again even where a current score exists.")
        var rerun = false

        @Option(help: "Most requests in this run.")
        var limit = 60

        func run() async throws {
            do {
                let paths = configOptions.paths
                let config = try configOptions.loadConfig()
                guard !GoldStore(paths: paths).cases().isEmpty else {
                    Stderr.write("No ideal outputs yet. Mark some in History, or run `vox gold add last`.")
                    return
                }
                // The same guards as the app's Run Now: never during a
                // dictation (the app's `DictationActivity` marker) or under
                // memory pressure, checked again before every request.
                let activity = DictationActivity(paths: paths)
                let reasons = EvalGate.waitReasons(
                    manual: true, dictating: activity.isActive(), lastDictationEnded: nil, now: Date(),
                    conditions: EvalConditions(system: MacSystemConditions().current())
                )
                guard reasons.isEmpty else {
                    throw VoxError.config("Not now: \(reasons.map(\.summary).joined(separator: ", "))")
                }
                var engine = EvalEngine(paths: paths, config: config)
                engine.maxRequests = max(1, limit)
                let report = await engine.runBatch(
                    trigger: .manual, allowSwaps: false, only: mode.map { [$0] }, rerun: rerun,
                    shouldContinue: {
                        guard !Task.isCancelled else { return false }
                        return EvalGate.mayContinue(
                            manual: true, dictating: activity.isActive(),
                            conditions: EvalConditions(system: MacSystemConditions().current())
                        )
                    },
                    progress: { Stderr.write($0) }
                )
                if report.interrupted { Stderr.write("Stopped early: a dictation started, or memory got tight.") }
                for problem in report.problems { Stderr.write("Note: \(problem)") }
                for skipped in report.skipped { Stderr.write("Skipped \(skipped)") }
                Stdout.write("Scored \(report.ran) output\(report.ran == 1 ? "" : "s")\(report.failed > 0 ? ", \(report.failed) failed" : "")\(report.retrying > 0 ? ", \(report.retrying) to retry (no answer)" : "") on corpus \(report.corpusVersion). See `vox eval`.")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct CandidateCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "candidate",
            abstract: "Add or remove a model or prompt version to compare.",
            subcommands: [Add.self, Remove.self]
        )

        struct Add: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Compare a mode with another model and/or prompt version.")
            @OptionGroup var configOptions: ConfigOptions
            @Option(help: "The LLM mode, e.g. smooth.") var mode: String
            @Option(help: "The model (default: the mode's own).") var model: String?
            @Option(help: "A prompt version id from `vox eval prompt list` (default: the mode's own).") var prompt: String?

            func run() throws {
                do {
                    let candidate = EvalCandidate(mode: mode, model: model, prompt: prompt)
                    let prompts = PromptStore(paths: configOptions.paths).variants()
                    _ = try configOptions.store.update { config in
                        var probe = config
                        probe.evaluation = EvaluationConfig(candidates: [candidate])
                        if let problem = EvalCandidates.resolve(config: probe, prompts: prompts, modesWithIdeals: []).problems.first {
                            throw VoxError.config(problem)
                        }
                        var evaluation = config.evaluation ?? EvaluationConfig()
                        var list = evaluation.candidates ?? []
                        if !list.contains(candidate) { list.append(candidate) }
                        evaluation.candidates = list
                        config.evaluation = evaluation
                    }
                    Stdout.write("Added \(mode) · \(model ?? "its model") · \(prompt ?? "its prompt").")
                } catch {
                    voxError(from: error).printToStderr()
                    throw voxExitCode(for: error)
                }
            }
        }

        struct Remove: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Stop comparing a candidate (its scores stay until reset).")
            @OptionGroup var configOptions: ConfigOptions
            @Option var mode: String
            @Option var model: String?
            @Option var prompt: String?

            func run() throws {
                do {
                    let candidate = EvalCandidate(mode: mode, model: model, prompt: prompt)
                    var removed = false
                    _ = try configOptions.store.update { config in
                        var evaluation = config.evaluation ?? EvaluationConfig()
                        let before = evaluation.candidates ?? []
                        evaluation.candidates = before.filter { $0 != candidate }
                        removed = evaluation.candidates?.count != before.count
                        config.evaluation = evaluation
                    }
                    Stdout.write(removed ? "Removed." : "No such candidate.")
                } catch {
                    voxError(from: error).printToStderr()
                    throw voxExitCode(for: error)
                }
            }
        }
    }

    struct PromptCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "prompt",
            abstract: "Saved prompt versions to compare with a mode's current prompt.",
            subcommands: [List.self, Add.self, Remove.self],
            defaultSubcommand: List.self
        )

        struct List: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List saved prompt versions.")
            @OptionGroup var configOptions: ConfigOptions
            func run() throws {
                let variants = PromptStore(paths: configOptions.paths).variants()
                guard !variants.isEmpty else {
                    Stderr.write("No prompt versions. Add one with `vox eval prompt add <id> --mode smooth --file prompt.txt`.")
                    return
                }
                for variant in variants {
                    Stdout.write("\(variant.id)  \(variant.mode)  \(variant.label)  #\(variant.hash)")
                }
            }
        }

        struct Add: ParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Save a prompt version for a mode.",
                discussion: "The mode's worked examples are kept unless --no-examples. Then compare it: vox eval candidate add --mode <mode> --prompt <id>."
            )
            @OptionGroup var configOptions: ConfigOptions
            @Argument(help: "A short id, e.g. smooth-v8.") var id: String
            @Option(help: "The LLM mode it is for.") var mode: String
            @Option(help: "What the dashboard calls it (default: the id).") var label: String?
            @Option(help: "Read the prompt from this file.") var file: String
            @Flag(help: "Send it without the mode's worked examples.") var noExamples = false

            func run() throws {
                do {
                    let config = try configOptions.loadConfig()
                    guard let definition = config.mode(named: mode), definition.kind == .llm else {
                        throw VoxError.config("'\(mode)' is not an LLM mode")
                    }
                    let text = try String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8)
                    let variant = PromptVariant(
                        id: id, mode: mode, label: label ?? id, prompt: text.trimmingCharacters(in: .whitespacesAndNewlines),
                        examples: noExamples ? [] : definition.examples
                    )
                    try PromptStore(paths: configOptions.paths).save(variant)
                    Stdout.write("Saved \(id) (#\(variant.hash)). Compare it: vox eval candidate add --mode \(mode) --prompt \(id)")
                } catch {
                    voxError(from: error).printToStderr()
                    throw voxExitCode(for: error)
                }
            }
        }

        struct Remove: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete a saved prompt version.")
            @OptionGroup var configOptions: ConfigOptions
            @Argument var id: String
            func run() throws {
                do {
                    let removed = try PromptStore(paths: configOptions.paths).remove(id)
                    Stdout.write(removed ? "Removed \(id)." : "No prompt version '\(id)'.")
                } catch {
                    voxError(from: error).printToStderr()
                    throw voxExitCode(for: error)
                }
            }
        }
    }

    struct Compare: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Blind A/B: pick the better of two outputs for one of your dictations.",
            discussion: """
                Shows what you said and two candidates' outputs in random order, without saying \
                which is which; after each pick it says. Picks rank candidates by your own judgment \
                (vox eval). Needs a terminal. Only outputs already scored are shown, so nothing is sent anywhere.
                """
        )
        @OptionGroup var configOptions: ConfigOptions
        @Option(help: "Stop after this many picks.") var count = 10

        func run() throws {
            guard isatty(FileHandle.standardInput.fileDescriptor) == 1 else {
                Stderr.write("vox eval compare needs a terminal.")
                throw ExitCode(1)
            }
            let paths = configOptions.paths
            let config = try configOptions.loadConfig()
            let store = PickStore(paths: paths)
            var skipped = Set<String>()
            var made = 0
            while made < count {
                let stamp = EraseGeneration(paths: paths).capture()
                let cases = GoldStore(paths: paths).cases()
                let engine = EvalEngine(paths: paths, config: config)
                let candidates = engine.candidates(cases: cases).candidates
                guard let pair = ComparePairing.next(
                    cases: cases, outputs: EvalResultsStore(paths: paths).allOutputs(), candidates: candidates,
                    picks: store.picks(), skipping: skipped, fingerprint: engine.fingerprints()
                ) else {
                    Stderr.write(made == 0
                        ? "Nothing to compare: it needs two candidates with different outputs for the same ideal (vox eval run)."
                        : "That's every pair for now.")
                    return
                }
                let judged = ComparePairing.judgedKey(pair.goldCase.id, pair.goldCase.revision, pair.left.candidateKey, pair.right.candidateKey)
                Stdout.write("")
                Stdout.write("\(pair.goldCase.scenario) — you said:")
                Stdout.write("  " + pair.goldCase.raw)
                Stdout.write("")
                Stdout.write("A: " + (pair.left.output ?? ""))
                Stdout.write("")
                Stdout.write("B: " + (pair.right.output ?? ""))
                Stdout.write("")
                FileHandle.standardError.write(Data("Better? [a] A  [b] B  [t] tie  [x] both wrong  [s] skip  [q] quit: ".utf8))
                guard let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() else { return }
                let verdict: ComparePick.Verdict
                switch answer {
                case "a": verdict = .left
                case "b": verdict = .right
                case "t": verdict = .tie
                case "x": verdict = .bothBad
                case "s": skipped.insert(judged); continue
                case "q", "": return
                default: Stderr.write("a, b, t, x, s or q."); continue
                }
                let pick = ComparePick(
                    caseID: pair.goldCase.id, caseRevision: pair.goldCase.revision,
                    leftKey: pair.left.candidateKey, rightKey: pair.right.candidateKey, verdict: verdict
                )
                switch (try? store.add(pick, begunAt: stamp)) ?? .droppedAfterErase {
                case .saved: break
                case .alreadyJudged:
                    Stderr.write("That pair was already judged (in another window?); your pick wasn't counted twice.")
                    continue
                case .idealChanged:
                    Stderr.write("That ideal was changed or removed meanwhile; the pick wasn't saved.")
                    continue
                case .droppedAfterErase:
                    Stderr.write("History was cleared; that pick wasn't saved.")
                    return
                }
                made += 1
                let title = { (key: String) in candidates.first { $0.key == key }?.title ?? key }
                Stdout.write("A was \(title(pair.left.candidateKey)); B was \(title(pair.right.candidateKey)).")
                if verdict == .bothBad {
                    // --mode keeps the ideal under the mode just judged.
                    Stdout.write(
                        "If the ideal itself needs work: vox gold add \(pair.goldCase.id.uuidString) --mode \(shellQuoted(pair.goldCase.mode)) --text \"…\""
                    )
                }
            }
        }
    }

    struct Reset: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete every evaluation result (keeps ideals and prompt versions).")
        @OptionGroup var configOptions: ConfigOptions
        @Flag(help: "Don't ask.") var yes = false

        func run() throws {
            let store = EvalResultsStore(paths: configOptions.paths)
            let count = store.allOutputs().count
            guard count > 0 else { Stderr.write("No evaluation results."); return }
            try confirmDestructive(.deleteEvalResults(count: count), yes: yes)
            do {
                try store.removeAll()
                Stdout.write("Deleted \(count) evaluation result\(count == 1 ? "" : "s").")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }
}

/// `text` as one shell word.
func shellQuoted(_ text: String) -> String {
    let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:/"))
    if !text.isEmpty, text.unicodeScalars.allSatisfy(safe.contains) { return text }
    return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
