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
//   not hot, Low Power Mode off).
// - A manual run (`vox eval run`, Run Now) skips the soft conditions but
//   never runs during a dictation or under memory pressure, and by default
//   only uses models that are already loaded (or an empty Ollama), so it
//   can't evict the dictation model while the owner is at the Mac.
//
// Models (`EvalModelPlan`): Ollama's `/api/ps` says what's resident. A
// candidate whose model is loaded (or an empty Ollama) runs with no swap.
// One that would push another model out runs only in deep idle and only
// up to `maxSwaps` per batch; afterwards the engine unloads it and loads
// the dictation model back with its keep_alive. The batch checks
// `shouldContinue` before every request and stops (restoring the
// dictation model) the moment the owner comes back or starts dictating.
//
// Local only: a candidate whose endpoint isn't on this Mac
// (`keepsDataOnDevice`) or isn't Ollama is skipped with a reason.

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

    /// Mid-batch: keep going? A dictation or the owner coming back stops a
    /// scheduled batch; a manual one stops only for a dictation or memory
    /// pressure.
    public static func mayContinue(manual: Bool, dictating: Bool, conditions: EvalConditions, threshold: TimeInterval = deepIdle) -> Bool {
        if dictating || conditions.system.memoryPressure >= .warning { return false }
        return manual || isAway(conditions, threshold: threshold)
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

    public var steps: [Step]
    /// Candidates left out, with why.
    public var skipped: [(key: String, title: String, reason: String)]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.steps == rhs.steps && lhs.skipped.map(\.key) == rhs.skipped.map(\.key)
            && lhs.skipped.map(\.reason) == rhs.skipped.map(\.reason)
    }

    /// Resident and no-swap candidates first, then swaps grouped by model
    /// (each model loads once), up to `maxSwaps` distinct models.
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
            return answer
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
                if names.isEmpty || resident.contains(InsightsAnalysisModelGate.normalizedModel(candidate.model)) {
                    plan.steps.append(Step(candidate: candidate, needsSwap: false, intoEmpty: names.isEmpty))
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

/// What a batch did.
public struct EvalBatchReport: Sendable, Equatable {
    public var ran: Int = 0
    public var failed: Int = 0
    public var swaps: Int = 0
    public var interrupted = false
    public var restored: String?
    public var skipped: [String] = []
    public var problems: [String] = []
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

    /// The ideals `candidate` has no current output for, newest first.
    public func pending(_ candidate: ResolvedCandidate, cases: [GoldCase], outputs: [EvalOutput], rerun: Bool = false) -> [GoldCase] {
        let byID = Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return cases
            .filter { $0.mode == candidate.mode.name }
            .filter { rerun || !EvalSummaries.isCurrent(byID[EvalOutput.id(candidateKey: candidate.key, caseID: $0.id)], for: $0) }
            .sorted { $0.revisedAt > $1.revisedAt }
    }

    /// Runs one batch. `allowSwaps` only in deep idle (or when asked).
    /// `shouldContinue` is checked before every request.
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
        var (candidates, problems) = candidates(cases: cases)
        report.problems = problems
        if let only { candidates = candidates.filter { only.contains($0.key) || only.contains($0.mode.name) } }
        candidates = candidates.filter { !pending($0, cases: cases, outputs: outputs, rerun: rerun).isEmpty }
        guard !candidates.isEmpty else { return report }

        let plan = await EvalModelPlan.make(candidates: candidates, probe: probe, allowSwaps: allowSwaps, maxSwaps: maxSwaps)
        report.skipped = plan.skipped.map { "\($0.title): \($0.reason)" }
        let vocabulary = VocabularyEntry.merge(
            user: config.vocabulary, corpus: CorpusVocabularyStore(paths: paths).loadForInference()
        )
        let caseIDs = Set(cases.map(\.id))
        var loadedForEval: (llm: LLMConfig, model: String)?
        var ranModels = Set<String>()
        var requests = 0

        batch: for step in plan.steps {
            let candidate = step.candidate
            let runner = ModeRunner(llmConfig: config.llm, clientFactory: clientFactory)
            var cold = false
            if step.needsSwap {
                let model = InsightsAnalysisModelGate.normalizedModel(candidate.model)
                if loadedForEval.map({ InsightsAnalysisModelGate.normalizedModel($0.model) }) != model {
                    guard await shouldContinue() else { report.interrupted = true; break batch }
                    if let previous = loadedForEval { await control.unload(previous.llm, model: previous.model) }
                    progress?("Loading \(candidate.model)…")
                    report.swaps += 1
                    loadedForEval = (candidate.llm, candidate.model)
                    guard await control.load(candidate.llm, model: candidate.model) else {
                        report.skipped.append("\(candidate.title): \(candidate.model) didn't load")
                        continue batch
                    }
                    cold = true
                }
            }
            var filed: [EvalOutput] = []
            var latencies: [Int] = []
            var errors = 0
            var similarities: [Double] = []
            for goldCase in pending(candidate, cases: cases, outputs: outputs, rerun: rerun) {
                guard requests < maxRequests else { break }
                guard await shouldContinue() else { report.interrupted = true; break }
                requests += 1
                ranModels.insert(InsightsAnalysisModelGate.normalizedModel(candidate.model))
                let clock = Date()
                var output: EvalOutput
                do {
                    let result = try await runner.run(
                        transcript: goldCase.raw, mode: candidate.mode, vocabulary: vocabulary, applyOutputGuard: false
                    )
                    let latency = Int(Date().timeIntervalSince(clock) * 1000)
                    let score = EvalScoring.score(
                        raw: goldCase.raw, output: result.text, ideal: goldCase.ideal,
                        outputGuard: candidate.mode.effectiveOutputGuard, vocabulary: config.vocabulary
                    )
                    output = EvalOutput(
                        candidateKey: candidate.key, caseID: goldCase.id, caseRevision: goldCase.revision,
                        output: result.text, error: nil, latencyMs: latency, score: score, ranAt: now(), cold: cold
                    )
                    if !cold { latencies.append(latency) }
                    similarities.append(score.similarity)
                    errors += score.errorCount
                    report.ran += 1
                } catch {
                    output = EvalOutput(
                        candidateKey: candidate.key, caseID: goldCase.id, caseRevision: goldCase.revision,
                        output: nil, error: Self.message(for: error),
                        latencyMs: Int(Date().timeIntervalSince(clock) * 1000), score: nil, ranAt: now(), cold: cold
                    )
                    errors += 1
                    report.failed += 1
                }
                cold = false
                filed.append(output)
                progress?("[\(candidate.title)] \(goldCase.scenario): \(output.score.map { "\(Int(($0.similarity * 100).rounded()))%" } ?? "error")")
            }
            if !filed.isEmpty {
                // An erase since the batch began drops these.
                _ = try? results.record(filed, keepingCases: caseIDs, begunAt: stamp)
                results.appendRun(EvalRunRecord(
                    at: now(), trigger: trigger, candidateKey: candidate.key, mode: candidate.mode.name,
                    model: candidate.model, promptLabel: candidate.promptLabel, corpusVersion: report.corpusVersion,
                    cases: filed.count, errors: errors,
                    meanSimilarity: similarities.isEmpty ? nil : similarities.reduce(0, +) / Double(similarities.count),
                    p50LatencyMs: latencies.isEmpty ? nil : ModeEval.percentile(latencies, 50),
                    interrupted: report.interrupted ? true : nil
                ))
            }
            if report.interrupted || requests >= maxRequests { break }
        }

        // A model loaded into an empty Ollama goes again, unless it is the
        // one you dictate with.
        let dictationModel = config.defaultDictationLLM.map { InsightsAnalysisModelGate.normalizedModel($0.model) }
        var unloaded = Set<String>()
        for step in plan.steps where step.intoEmpty && ranModels.contains(InsightsAnalysisModelGate.normalizedModel(step.candidate.model)) {
            let model = InsightsAnalysisModelGate.normalizedModel(step.candidate.model)
            guard model != dictationModel, unloaded.insert(model).inserted else { continue }
            await control.unload(step.candidate.llm, model: step.candidate.model)
        }
        // Put the dictation model back, so the next dictation doesn't pay
        // for this batch's swap.
        if let loaded = loadedForEval {
            await control.unload(loaded.llm, model: loaded.model)
            if let dictation = config.defaultDictationLLM, dictation.isLoopbackEndpoint {
                _ = await control.load(dictation, model: dictation.model)
                report.restored = dictation.model
            }
        }
        return report
    }
}

extension EvalEngine {
    /// A thrown error's message, for a failed output.
    static func message(for error: Error) -> String {
        (error as? VoxError)?.message ?? error.localizedDescription
    }
}
