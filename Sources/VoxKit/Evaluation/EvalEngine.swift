import CryptoKit
import Foundation

// The evaluation engine: runs each candidate (mode × model × prompt
// version) on the ideals saved for its mode, scores the outputs, and files
// them. It never changes which model or prompt a mode uses.
//
// When it may run (`EvalGate`), on top of #68's Insights queue gates:
//
// - Scheduled runs need **deep idle**: the screen locked, or no input for
//   20 minutes, and the Mac on power. Insights' own conditions also hold
//   (no dictation in the last 2 minutes, no memory pressure, ≥2 GB free,
//   not hot, Low Power Mode off), and are checked again before every
//   request: unplugging, Low Power Mode, heat or the owner coming back
//   stops the batch.
// - A manual run (`vox eval run`, Run Now) skips the soft conditions. The
//   app's stops for a dictation and memory pressure; the CLI can't see a
//   dictation, so it stops for memory pressure only. Neither swaps models:
//   only a model already loaded runs, or one model on an empty Ollama, and
//   residency is probed again before each model change, so a dictation
//   model loaded mid-run is never pushed out.
//
// Models (`EvalModelPlan`): Ollama's `/api/ps` says what's resident. A
// candidate whose model is loaded runs with no swap, and so does the first
// model on an empty Ollama (after which that server counts as holding it).
// One that would push another model out runs only in deep idle and only up
// to `maxSwaps` per batch, loaded with a short keep_alive and with no
// keep_alive re-assert after its requests. Afterwards (also after an
// interruption: the cleanup runs in a detached task that the batch's
// cancellation doesn't reach) the engine unloads what it loaded and loads
// back every model that was resident before the batch and isn't now, each
// with its mode's own keep_alive.
//
// Results are fingerprinted (`EvalFingerprint`): an output counts as current
// only for the same ideal text and transcript, endpoint and generation
// settings, glossary and guard. A request cut short by a cancellation (a
// dictation starting) is never filed; the ideal stays pending.
//
// Local only: a candidate whose endpoint or model isn't on this Mac
// (`keepsDataOnDevice`, which also catches Ollama cloud models) or isn't
// Ollama is skipped with a reason.

/// Why the engine isn't running now.
public enum EvalWaitReason: Equatable, Sendable {
    case analysis(AnalysisWaitReason)
    case onBattery
    /// Not locked and not away long enough yet.
    case notAway(minutesLeft: Int)
    case scheduleOff
    case noIdeals

    public var summary: String {
        switch self {
        case .analysis(let reason): return reason.summary
        case .onBattery: return "the Mac is on battery"
        case .notAway(let minutes): return "waiting until you're away (\(minutes) min more, or lock the screen)"
        case .scheduleOff: return "scheduled runs are off"
        case .noIdeals: return "no ideal outputs saved yet"
        }
    }
}

/// The Mac's state as the engine sees it.
public struct EvalConditions: Equatable, Sendable {
    public var system: SystemConditions
    /// `nil` when it can't be read (treated as unlocked).
    public var screenLocked: Bool?
    /// `nil` when it can't be read (treated as on battery).
    public var onACPower: Bool?

    public init(system: SystemConditions = SystemConditions(), screenLocked: Bool? = nil, onACPower: Bool? = nil) {
        self.system = system
        self.screenLocked = screenLocked
        self.onACPower = onACPower
    }
}

public enum EvalGate {
    /// No input for this long counts as away.
    public static let deepIdle: TimeInterval = 20 * 60

    /// The owner is away: screen locked, or idle for `deepIdle`. Unknown
    /// idle time with an unlocked screen is not away.
    public static func isAway(_ conditions: EvalConditions, threshold: TimeInterval = deepIdle) -> Bool {
        if conditions.screenLocked == true { return true }
        guard let idle = conditions.system.userIdleSeconds else { return false }
        return idle >= threshold
    }

    /// Every reason to wait; empty means go.
    public static func waitReasons(
        manual: Bool,
        dictating: Bool,
        lastDictationEnded: Date?,
        now: Date,
        conditions: EvalConditions,
        policy: InsightsAnalysisQueuePolicy = InsightsAnalysisQueuePolicy(),
        threshold: TimeInterval = deepIdle
    ) -> [EvalWaitReason] {
        var reasons = policy.waitReasons(
            dictating: dictating, lastDictationEnded: lastDictationEnded, now: now,
            conditions: conditions.system, manual: manual
        ).filter { $0 != .userActive }.map(EvalWaitReason.analysis)
        guard !manual else { return reasons }
        if conditions.onACPower != true { reasons.append(.onBattery) }
        if !isAway(conditions, threshold: threshold) {
            let idle = conditions.system.userIdleSeconds ?? 0
            reasons.append(.notAway(minutesLeft: max(1, Int(((threshold - idle) / 60).rounded(.up)))))
        }
        return reasons
    }

    /// Mid-batch: keep going? A dictation, an Insights analysis pass or
    /// memory pressure stops any batch. A scheduled one also stops when the
    /// owner comes back, the Mac goes on battery or into Low Power Mode, or
    /// it gets hot.
    public static func mayContinue(
        manual: Bool, dictating: Bool, analysisRunning: Bool = false, conditions: EvalConditions,
        threshold: TimeInterval = deepIdle
    ) -> Bool {
        if dictating || analysisRunning || conditions.system.memoryPressure >= .warning { return false }
        if manual { return true }
        guard conditions.onACPower == true, !conditions.system.lowPowerMode, conditions.system.thermal < .serious else {
            return false
        }
        return isAway(conditions, threshold: threshold)
    }
}

/// Loading and unloading models, as the engine needs it. The real one is
/// `OllamaControl`; tests use a fake and never touch Ollama.
public protocol EvalModelControl: Sendable {
    func load(_ llm: LLMConfig, model: String) async -> Bool
    func unload(_ llm: LLMConfig, model: String) async
}

public struct OllamaEvalModelControl: EvalModelControl {
    public init() {}
    public func load(_ llm: LLMConfig, model: String) async -> Bool {
        await OllamaControl.preload(config: llm, model: model) != nil
    }
    public func unload(_ llm: LLMConfig, model: String) async {
        await OllamaControl.unload(config: llm, model: model)
    }
}

/// Which candidates a batch may run, in what order, and which need a swap.
public struct EvalModelPlan: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public var candidate: ResolvedCandidate
        /// Loading its model would push a resident one out.
        public var needsSwap: Bool
        /// Nothing was loaded: its model loads into an empty Ollama, and is
        /// unloaded after so it doesn't sit next to the dictation model.
        public var intoEmpty = false
    }

    /// What one server had loaded when the batch was planned.
    public struct Residency: Equatable, Sendable {
        public var llm: LLMConfig
        public var models: [String]
    }

    public var steps: [Step]
    /// Candidates left out, with why.
    public var skipped: [(key: String, title: String, reason: String)]
    /// Per Ollama server, the models resident before the batch: the ones a
    /// batch that swapped puts back.
    public var residentBefore: [Residency] = []

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.steps == rhs.steps && lhs.skipped.map(\.key) == rhs.skipped.map(\.key)
            && lhs.skipped.map(\.reason) == rhs.skipped.map(\.reason) && lhs.residentBefore == rhs.residentBefore
    }

    /// Resident and no-swap candidates first, then swaps grouped by model
    /// (each model loads once), up to `maxSwaps` distinct models. An empty
    /// server takes one model with no swap; after that it counts as holding
    /// that model, so a second model there is a swap (or, without swaps,
    /// skipped).
    public static func make(
        candidates: [ResolvedCandidate], probe: OllamaLoadedModelsProbe, allowSwaps: Bool, maxSwaps: Int
    ) async -> EvalModelPlan {
        var plan = EvalModelPlan(steps: [], skipped: [])
        var answers: [(server: String, residency: OllamaResidency)] = []
        func residency(_ llm: LLMConfig) async -> OllamaResidency {
            if let known = answers.first(where: { InsightsAnalysisModelGate.sameLoopbackServer($0.server, llm.baseURL) }) {
                return known.residency
            }
            let answer = await probe.residency(baseURL: llm.baseURL)
            answers.append((llm.baseURL, answer))
            if case .loaded(let names) = answer { plan.residentBefore.append(Residency(llm: llm, models: names)) }
            return answer
        }
        func assume(_ llm: LLMConfig, holds model: String) {
            guard let index = answers.firstIndex(where: { InsightsAnalysisModelGate.sameLoopbackServer($0.server, llm.baseURL) }) else { return }
            answers[index].residency = .loaded([model])
        }
        var swaps: [ResolvedCandidate] = []
        for candidate in candidates {
            func skip(_ reason: String) { plan.skipped.append((candidate.key, candidate.title, reason)) }
            guard candidate.llm.keepsDataOnDevice else {
                skip("sends to \(candidate.llm.destinationDescription); the engine only uses models on this Mac")
                continue
            }
            switch await residency(candidate.llm) {
            case .notRunning: skip("Ollama isn't running")
            case .notOllama: skip("the endpoint isn't Ollama, so Vox can't tell which models are loaded")
            case .unknown: skip("Ollama didn't say which models are loaded")
            case .loaded(let names):
                let resident = Set(names.map(InsightsAnalysisModelGate.normalizedModel))
                if names.isEmpty {
                    plan.steps.append(Step(candidate: candidate, needsSwap: false, intoEmpty: true))
                    assume(candidate.llm, holds: candidate.model)
                } else if resident.contains(InsightsAnalysisModelGate.normalizedModel(candidate.model)) {
                    plan.steps.append(Step(candidate: candidate, needsSwap: false))
                } else if allowSwaps {
                    swaps.append(candidate)
                } else {
                    skip("loading \(candidate.model) could unload \(names.joined(separator: ", ")); runs when you're away")
                }
            }
        }
        var models: [String] = []
        for candidate in swaps {
            let model = InsightsAnalysisModelGate.normalizedModel(candidate.model)
            if !models.contains(model) {
                guard models.count < maxSwaps else {
                    plan.skipped.append((candidate.key, candidate.title, "over this batch's limit of \(maxSwaps) model loads"))
                    continue
                }
                models.append(model)
            }
        }
        for model in models {
            for candidate in swaps where InsightsAnalysisModelGate.normalizedModel(candidate.model) == model {
                plan.steps.append(Step(candidate: candidate, needsSwap: true))
            }
        }
        return plan
    }
}

/// Everything an output and its score depend on beyond the candidate key.
public enum EvalFingerprint {
    /// A short hash of the ideal (text, transcript), the endpoint and
    /// generation settings the request goes out with, the glossary it gets,
    /// the guard and the vocabulary it is scored with. No key or credential
    /// is part of it.
    public static func make(
        candidate: ResolvedCandidate, goldCase: GoldCase, glossary: [String], scoringVocabulary: [String]
    ) -> String {
        let llm = candidate.llm
        let guardJSON = (try? JSONEncoder.sorted.encode(candidate.mode.effectiveOutputGuard))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "-"
        let parts: [String] = [
            goldCase.raw, goldCase.ideal,
            llm.baseURL, InsightsAnalysisModelGate.normalizedModel(llm.model), "\(llm.temperature)",
            llm.maxOutputTokens.map(String.init) ?? "-", llm.outputTokenFactor.map { "\($0)" } ?? "-",
            "\(llm.disableThinking ?? false)", "\(llm.minimumTranscriptWords)",
            glossary.joined(separator: "\u{1f}"), guardJSON, scoringVocabulary.sorted().joined(separator: "\u{1f}"),
        ]
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1e}").utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

extension JSONEncoder {
    fileprivate static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

/// What a batch did.
public struct EvalBatchReport: Sendable, Equatable {
    public var ran: Int = 0
    public var failed: Int = 0
    public var swaps: Int = 0
    public var interrupted = false
    /// Models loaded back after the batch (they were resident before it).
    public var restored: [String] = []
    public var skipped: [String] = []
    public var problems: [String] = []
    /// Requests that timed out or lost the connection: tried again in a
    /// later run (`EvalRetry`), not counted in `failed`.
    public var retrying: Int = 0
    public var corpusVersion = ""
}

public struct EvalEngine: Sendable {
    public let paths: VoxPaths
    public let config: VoxConfig
    public let probe: OllamaLoadedModelsProbe
    public let control: EvalModelControl
    public let clientFactory: @Sendable (LLMConfig) throws -> ChatCompletionClient
    /// Distinct models a batch may load over a resident one.
    public var maxSwaps = 2
    /// Requests per batch, so one run never holds the GPU for long.
    public var maxRequests = 60
    /// The keep_alive a candidate model is loaded with: long enough for its
    /// requests, short enough that one left behind (a crash) goes soon.
    public static let candidateKeepAlive = "2m"

    public init(
        paths: VoxPaths, config: VoxConfig, probe: OllamaLoadedModelsProbe = OllamaPSProbe(),
        control: EvalModelControl = OllamaEvalModelControl(),
        clientFactory: @escaping @Sendable (LLMConfig) throws -> ChatCompletionClient = { try LiteLLMClient(config: $0) }
    ) {
        self.paths = paths
        self.config = config
        self.probe = probe
        self.control = control
        self.clientFactory = clientFactory
    }

    public func candidates(cases: [GoldCase]) -> (candidates: [ResolvedCandidate], problems: [String]) {
        EvalCandidates.resolve(
            config: config, prompts: PromptStore(paths: paths).variants(), modesWithIdeals: Set(cases.map(\.mode))
        )
    }

    /// The vocabulary requests get (user plus seeded terms).
    func vocabulary() -> [VocabularyEntry] {
        VocabularyEntry.merge(user: config.vocabulary, corpus: CorpusVocabularyStore(paths: paths).loadForInference())
    }

    /// `EvalFingerprint` for each candidate and ideal, as a batch would run
    /// them today. Status and the Evaluation pane use it to tell current
    /// results from stale ones.
    public func fingerprints() -> @Sendable (ResolvedCandidate, GoldCase) -> String {
        let vocabulary = vocabulary()
        let scoring = config.vocabulary
        return { candidate, goldCase in
            let glossary = LLMGlossary.terms(
                for: goldCase.raw.trimmingCharacters(in: .whitespacesAndNewlines), vocabulary: vocabulary,
                includeSeeded: candidate.llm.keepsDataOnDevice
            )
            return EvalFingerprint.make(candidate: candidate, goldCase: goldCase, glossary: glossary, scoringVocabulary: scoring)
        }
    }

    /// The ideals `candidate` has no current output for, or whose last
    /// request failed transiently and is due again, newest first.
    public func pending(
        _ candidate: ResolvedCandidate, cases: [GoldCase], outputs: [EvalOutput], rerun: Bool = false,
        fingerprint: (ResolvedCandidate, GoldCase) -> String, now: Date = Date()
    ) -> [GoldCase] {
        let byID = Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return cases
            .filter { $0.mode == candidate.mode.name }
            .filter {
                let output = byID[EvalOutput.id(candidateKey: candidate.key, caseID: $0.id)]
                guard !rerun, EvalSummaries.isCurrent(output, for: $0, fingerprint: fingerprint(candidate, $0)) else { return true }
                return EvalRetry.retryAt(output!).map { $0 <= now } ?? false
            }
            .sorted { $0.revisedAt > $1.revisedAt }
    }

    /// What the cleanup after a batch has to undo.
    struct Cleanup: Sendable {
        var swapped: (llm: LLMConfig, model: String)?
        /// Models the batch loaded into a server that didn't hold them.
        var loadedByEval: [(llm: LLMConfig, model: String)] = []
        var residentBefore: [EvalModelPlan.Residency] = []
        var swaps = 0
    }

    /// Runs one batch. `allowSwaps` only in deep idle. `shouldContinue` is
    /// checked before every model load and every request; when it says
    /// stop (or the task is cancelled) the batch ends, and its cleanup
    /// still runs, outside the cancelled task.
    public func runBatch(
        trigger: EvalRunRecord.Trigger,
        allowSwaps: Bool,
        only: Set<String>? = nil,
        rerun: Bool = false,
        now: @Sendable () -> Date = { Date() },
        shouldContinue: @Sendable () async -> Bool,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> EvalBatchReport {
        var report = EvalBatchReport()
        let stamp = EraseGeneration(paths: paths).capture()
        let gold = GoldStore(paths: paths)
        let cases = gold.cases()
        report.corpusVersion = GoldStore.version(of: cases)
        let results = EvalResultsStore(paths: paths)
        let outputs = results.allOutputs()
        let previousOutputs = Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fingerprint = fingerprints()
        var (candidates, problems) = candidates(cases: cases)
        report.problems = problems
        if let only { candidates = candidates.filter { only.contains($0.key) || only.contains($0.mode.name) } }
        candidates = candidates.filter { !pending($0, cases: cases, outputs: outputs, rerun: rerun, fingerprint: fingerprint, now: now()).isEmpty }
        guard !candidates.isEmpty else { return report }

        let plan = await EvalModelPlan.make(candidates: candidates, probe: probe, allowSwaps: allowSwaps, maxSwaps: maxSwaps)
        report.skipped = plan.skipped.map { "\($0.title): \($0.reason)" }
        let vocabulary = vocabulary()
        let caseIDs = Set(cases.map(\.id))
        var cleanup = Cleanup(residentBefore: plan.residentBefore)
        var requests = 0
        /// The model each server holds for the batch so far.
        var current: [(server: String, model: String)] = []
        func holds(_ llm: LLMConfig) -> String? {
            current.first { InsightsAnalysisModelGate.sameLoopbackServer($0.server, llm.baseURL) }?.model
        }
        func setHolds(_ llm: LLMConfig, _ model: String) {
            current.removeAll { InsightsAnalysisModelGate.sameLoopbackServer($0.server, llm.baseURL) }
            current.append((llm.baseURL, model))
        }
        func wasResident(_ llm: LLMConfig, _ model: String) -> Bool {
            plan.residentBefore.contains {
                InsightsAnalysisModelGate.sameLoopbackServer($0.llm.baseURL, llm.baseURL)
                    && $0.models.map(InsightsAnalysisModelGate.normalizedModel).contains(model)
            }
        }

        batch: for step in plan.steps {
            let candidate = step.candidate
            let model = InsightsAnalysisModelGate.normalizedModel(candidate.model)
            // Requests carry no keep_alive (Ollama's /v1 ignores it) and
            // skip ModeRunner's re-assert; the load above set a short one.
            let mode = candidate.mode
            let runner = ModeRunner(llmConfig: config.llm, clientFactory: clientFactory)
            var cold = false
            if holds(candidate.llm) != model {
                guard await shouldContinue() else { report.interrupted = true; break batch }
                if step.needsSwap {
                    if let previous = cleanup.swapped { await control.unload(previous.llm, model: previous.model) }
                    progress?("Loading \(candidate.model)…")
                    report.swaps += 1
                    var load = candidate.llm
                    load.keepAlive = Self.candidateKeepAlive
                    cleanup.swapped = (load, candidate.model)
                    guard await control.load(load, model: candidate.model) else {
                        report.skipped.append("\(candidate.title): \(candidate.model) didn't load")
                        continue batch
                    }
                    cold = true
                } else {
                    // No swap planned: look again, since a dictation (or the
                    // server's own expiry) may have changed what's loaded.
                    switch await probe.residency(baseURL: candidate.llm.baseURL) {
                    case .loaded(let names) where names.isEmpty:
                        cold = true
                    case .loaded(let names) where names.map(InsightsAnalysisModelGate.normalizedModel).contains(model):
                        break
                    case .loaded(let names):
                        report.skipped.append("\(candidate.title): loading \(candidate.model) could unload \(names.joined(separator: ", ")) now")
                        continue batch
                    default:
                        report.skipped.append("\(candidate.title): Ollama stopped answering")
                        continue batch
                    }
                    if cold, !wasResident(candidate.llm, model) {
                        cleanup.loadedByEval.append((candidate.llm, candidate.model))
                    }
                }
                setHolds(candidate.llm, model)
            }
            var filed: [EvalOutput] = []
            var latencies: [Int] = []
            var errors = 0
            var similarities: [Double] = []
            for goldCase in pending(candidate, cases: cases, outputs: outputs, rerun: rerun, fingerprint: fingerprint, now: now()) {
                guard requests < maxRequests else { break }
                guard await shouldContinue() else { report.interrupted = true; break }
                requests += 1
                let clock = Date()
                let inputs = fingerprint(candidate, goldCase)
                var output: EvalOutput
                do {
                    let result = try await runner.run(
                        transcript: goldCase.raw, mode: mode, vocabulary: vocabulary, applyOutputGuard: false,
                        reassertKeepAlive: false
                    )
                    let latency = Int(Date().timeIntervalSince(clock) * 1000)
                    let score = EvalScoring.score(
                        raw: goldCase.raw, output: result.text, ideal: goldCase.ideal,
                        outputGuard: candidate.mode.effectiveOutputGuard, vocabulary: config.vocabulary
                    )
                    output = EvalOutput(
                        candidateKey: candidate.key, caseID: goldCase.id, caseRevision: goldCase.revision,
                        output: result.text, error: nil, latencyMs: latency, score: score, ranAt: now(), cold: cold,
                        inputsHash: inputs
                    )
                    if !cold { latencies.append(latency) }
                    similarities.append(score.similarity)
                    errors += score.errorCount
                    report.ran += 1
                } catch {
                    // Cut short by a dictation (or the owner coming back):
                    // not the model's failure. Leave the ideal pending.
                    let cutShort = Task.isCancelled || error is CancellationError
                    let stopping = cutShort ? true : !(await shouldContinue())
                    if stopping {
                        report.interrupted = true
                        break
                    }
                    // A timeout or a lost connection isn't the model's
                    // failure: count the attempt and try again later. A
                    // retry of the same inputs carries the count on.
                    let transient = EvalRetry.isTransient(error)
                    let previous = previousOutputs[EvalOutput.id(candidateKey: candidate.key, caseID: goldCase.id)]
                    let earlier = previous.flatMap {
                        $0.retryable == true && EvalSummaries.isCurrent($0, for: goldCase, fingerprint: inputs) ? $0.attempts ?? 1 : nil
                    } ?? 0
                    output = EvalOutput(
                        candidateKey: candidate.key, caseID: goldCase.id, caseRevision: goldCase.revision,
                        output: nil, error: Self.message(for: error),
                        latencyMs: Int(Date().timeIntervalSince(clock) * 1000), score: nil, ranAt: now(), cold: cold,
                        inputsHash: inputs, retryable: transient ? true : nil, attempts: earlier + 1
                    )
                    if output.awaitingRetry {
                        report.retrying += 1
                    } else {
                        errors += 1
                        report.failed += 1
                    }
                }
                cold = false
                filed.append(output)
                progress?("[\(candidate.title)] \(goldCase.scenario): \(output.score.map { "\(Int(($0.similarity * 100).rounded()))%" } ?? (output.awaitingRetry ? "no answer, will retry" : "error"))")
            }
            if !filed.isEmpty {
                // An erase since the batch began drops these, and the run
                // entry with them.
                if (try? results.record(filed, keepingCases: caseIDs, begunAt: stamp)) == true {
                    results.appendRun(EvalRunRecord(
                        at: now(), trigger: trigger, candidateKey: candidate.key, mode: candidate.mode.name,
                        model: candidate.model, promptLabel: candidate.promptLabel, corpusVersion: report.corpusVersion,
                        cases: filed.count, errors: errors,
                        meanSimilarity: similarities.isEmpty ? nil : similarities.reduce(0, +) / Double(similarities.count),
                        p50LatencyMs: latencies.isEmpty ? nil : ModeEval.percentile(latencies, 50),
                        interrupted: report.interrupted ? true : nil
                    ), begunAt: stamp)
                }
            }
            if report.interrupted || requests >= maxRequests { break }
        }

        // Detached: a cancelled batch (a dictation starting) must still put
        // the models back, and a cancelled task's requests fail at once.
        cleanup.swaps = report.swaps
        let finished = cleanup
        let engine = self
        report.restored = await Task.detached(priority: .userInitiated) {
            await engine.restore(after: finished)
        }.value
        return report
    }

    /// Unloads what the batch loaded (except a model a mode dictates with,
    /// loaded into an empty server: a free warm-up), then loads back every
    /// model that was resident before and isn't now, with the keep_alive
    /// of the mode that uses it. Returns the models loaded back.
    func restore(after cleanup: Cleanup) async -> [String] {
        let dictationModels = Set(config.llmModeEndpoints.map { InsightsAnalysisModelGate.normalizedModel($0.model) })
        var unloaded = Set<String>()
        for loaded in cleanup.loadedByEval {
            let model = InsightsAnalysisModelGate.normalizedModel(loaded.model)
            guard !dictationModels.contains(model), unloaded.insert(loaded.llm.baseURL + "|" + model).inserted else { continue }
            await control.unload(loaded.llm, model: loaded.model)
        }
        if let swapped = cleanup.swapped { await control.unload(swapped.llm, model: swapped.model) }
        guard cleanup.swaps > 0 || !cleanup.loadedByEval.isEmpty else { return [] }
        var restored: [String] = []
        for server in cleanup.residentBefore where !server.models.isEmpty {
            guard case .loaded(let now) = await probe.residency(baseURL: server.llm.baseURL) else { continue }
            let present = Set(now.map(InsightsAnalysisModelGate.normalizedModel))
            for model in server.models where !present.contains(InsightsAnalysisModelGate.normalizedModel(model)) {
                let normalized = InsightsAnalysisModelGate.normalizedModel(model)
                var llm = config.llmModeEndpoints.first {
                    InsightsAnalysisModelGate.sameLoopbackServer($0.baseURL, server.llm.baseURL)
                        && InsightsAnalysisModelGate.normalizedModel($0.model) == normalized
                } ?? config.llm
                if llm.baseURL != server.llm.baseURL, !InsightsAnalysisModelGate.sameLoopbackServer(llm.baseURL, server.llm.baseURL) {
                    llm.baseURL = server.llm.baseURL
                }
                guard llm.isLoopbackEndpoint else { continue }
                if await control.load(llm, model: model) { restored.append(model) }
            }
        }
        return restored
    }
}

extension EvalEngine {
    /// A thrown error's message, for a failed output.
    static func message(for error: Error) -> String {
        (error as? VoxError)?.message ?? error.localizedDescription
    }
}
