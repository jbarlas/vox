import XCTest

@testable import VoxKit

// Everything here runs on fakes: no Ollama (the probe is a stub and every
// endpoint is an unreachable port), no system state, no real clock.

private let unreachable = "http://127.0.0.1:9/v1"

private final class FakeProbe: OllamaLoadedModelsProbe, @unchecked Sendable {
    var answer: OllamaResidency
    private(set) var calls = 0
    init(_ loaded: [String]) { answer = .loaded(loaded) }
    init(answer: OllamaResidency) { self.answer = answer }
    var loaded: [String] {
        get { if case .loaded(let names) = answer { return names } else { return [] } }
        set { answer = .loaded(newValue) }
    }
    /// Runs while the probe is "in flight".
    var duringCall: (@Sendable () -> Void)?
    func residency(baseURL: String) async -> OllamaResidency {
        calls += 1
        duringCall?()
        return answer
    }
}

private final class FakeConditions: SystemConditionsSource, @unchecked Sendable {
    var value = SystemConditions(availableMemoryBytes: 16 << 30, userIdleSeconds: 600)
    func current() -> SystemConditions { value }
}

@MainActor
private final class FakeScheduler: BackgroundActivityScheduling {
    var block: ((@escaping @MainActor (Bool) -> Void) -> Void)?
    var invalidated = 0
    var shouldDefer = false
    func schedule(_ block: @escaping @MainActor (@escaping @MainActor (Bool) -> Void) -> Void) { self.block = block }
    func invalidate() {
        invalidated += 1
        block = nil
    }

    /// Fires the activity like macOS would and returns what it reported.
    func fire() async -> Bool? {
        guard let block else { return nil }
        return await withCheckedContinuation { continuation in
            block { deferred in continuation.resume(returning: deferred) }
        }
    }
}

@MainActor
private final class FakeWork: InsightsAnalysisWork {
    var pending: Int
    var candidates = [LLMConfig(baseURL: unreachable, model: "gemma4:26b")]
    var usedModels: [String] = []
    var batches = 0
    var outcome: AnalysisBatchOutcome = .finished
    /// When set, a batch waits here until resumed or cancelled.
    var gate: CheckedContinuation<Void, Never>?
    var holdBatches = false

    init(pending: Int) { self.pending = pending }

    var hasPendingAnalysis: Bool { pending > 0 }
    func analysisCandidates() -> [LLMConfig] { candidates }
    func runAnalysisBatch(using llm: LLMConfig) async -> AnalysisBatchOutcome {
        batches += 1
        usedModels.append(llm.model)
        if holdBatches {
            await withTaskCancellationHandler {
                await withCheckedContinuation { self.gate = $0 }
            } onCancel: {
                Task { @MainActor in self.release() }
            }
            if Task.isCancelled { return .cancelled }
        }
        if outcome == .finished { pending = max(0, pending - 10) }
        return outcome
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

private final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_000_000)
}

/// Records every wake-up the queue asks for, synchronously, and never fires
/// one on its own: the only drains are the ones a test runs itself.
@MainActor
private final class FakeWakes: WakeScheduling {
    final class Request: WakeHandle {
        let seconds: TimeInterval
        let fire: @MainActor () -> Void
        private(set) var cancelled = false
        init(seconds: TimeInterval, fire: @escaping @MainActor () -> Void) {
            self.seconds = seconds
            self.fire = fire
        }
        func cancel() { cancelled = true }
    }

    private(set) var requests: [Request] = []
    /// The wake-up still armed (each new one cancels the last).
    var armed: Request? { requests.last.flatMap { $0.cancelled ? nil : $0 } }

    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> WakeHandle {
        let request = Request(seconds: seconds, fire: fire)
        requests.append(request)
        return request
    }
}

@MainActor
final class InsightsAnalysisQueueTests: XCTestCase {
    private var work: FakeWork!
    private var probe: FakeProbe!
    private var conditions: FakeConditions!
    private var scheduler: FakeScheduler!
    private var clock: Clock!
    private var wakes: FakeWakes!
    private var queue: InsightsAnalysisQueue!

    override func setUp() async throws {
        work = FakeWork(pending: 25)
        probe = FakeProbe(["gemma4:26b"])
        conditions = FakeConditions()
        scheduler = FakeScheduler()
        clock = Clock()
        wakes = FakeWakes()
        let clock = clock!
        queue = InsightsAnalysisQueue(
            work: work, conditions: conditions, probe: probe, scheduler: scheduler,
            now: { clock.now },
            wakes: wakes
        )
    }

    // MARK: Policy (pure)

    func testPolicyWaitsDuringAndJustAfterADictation() {
        let policy = InsightsAnalysisQueuePolicy()
        let now = Date()
        let calm = SystemConditions(availableMemoryBytes: 16 << 30)
        XCTAssertEqual(
            policy.waitReasons(dictating: true, lastDictationEnded: nil, now: now, conditions: calm, manual: false),
            [.dictating]
        )
        XCTAssertEqual(
            policy.waitReasons(dictating: false, lastDictationEnded: now.addingTimeInterval(-30), now: now, conditions: calm, manual: false),
            [.recentDictation(secondsLeft: 90)]
        )
        XCTAssertEqual(
            policy.waitReasons(dictating: false, lastDictationEnded: now.addingTimeInterval(-121), now: now, conditions: calm, manual: false),
            []
        )
    }

    func testPolicyWaitsUnderMemoryPressureHeatAndLowPower() {
        let policy = InsightsAnalysisQueuePolicy()
        let now = Date()
        let stressed = SystemConditions(
            memoryPressure: .warning, availableMemoryBytes: 1 << 30, thermal: .serious, lowPowerMode: true
        )
        XCTAssertEqual(
            policy.waitReasons(dictating: false, lastDictationEnded: nil, now: now, conditions: stressed, manual: false),
            [.memoryPressure, .lowMemory, .thermal, .lowPowerMode]
        )
        // Fair is fine; only serious or critical waits.
        XCTAssertEqual(
            policy.waitReasons(
                dictating: false, lastDictationEnded: nil, now: now,
                conditions: SystemConditions(thermal: .fair), manual: false
            ),
            []
        )
    }

    func testManualSkipsSoftConditionsButNotHardOnes() {
        let policy = InsightsAnalysisQueuePolicy(requireUserIdle: true)
        let now = Date()
        let busy = SystemConditions(availableMemoryBytes: 16 << 30, thermal: .serious, lowPowerMode: true, userIdleSeconds: 1)
        XCTAssertEqual(
            policy.waitReasons(dictating: false, lastDictationEnded: now, now: now, conditions: busy, manual: true),
            []
        )
        XCTAssertEqual(
            policy.waitReasons(
                dictating: true, lastDictationEnded: nil, now: now,
                conditions: SystemConditions(memoryPressure: .critical), manual: true
            ),
            [.dictating, .memoryPressure]
        )
    }

    func testUserIdleOnlyWhenRequired() {
        let now = Date()
        let active = SystemConditions(userIdleSeconds: 5)
        XCTAssertEqual(
            InsightsAnalysisQueuePolicy(requireUserIdle: false)
                .waitReasons(dictating: false, lastDictationEnded: nil, now: now, conditions: active, manual: false),
            []
        )
        XCTAssertEqual(
            InsightsAnalysisQueuePolicy(requireUserIdle: true)
                .waitReasons(dictating: false, lastDictationEnded: nil, now: now, conditions: active, manual: false),
            [.userActive]
        )
    }

    func testTimingDelay() {
        let now = Date()
        XCTAssertNil(InsightsAnalysisTiming.delay(isDictating: true, lastDictationEnded: nil, now: now, scheduleDelay: 0))
        XCTAssertEqual(InsightsAnalysisTiming.delay(isDictating: false, lastDictationEnded: nil, now: now, scheduleDelay: 60), 60)
        XCTAssertEqual(
            InsightsAnalysisTiming.delay(isDictating: false, lastDictationEnded: now.addingTimeInterval(-20), now: now, scheduleDelay: 15),
            100
        )
    }

    // MARK: Model gate (what's resident, not what config says)

    private func choose(_ models: [String], loaded: OllamaResidency) async -> (InsightsAnalysisModelGate.Decision, Int) {
        let probe = FakeProbe(answer: loaded)
        let decision = await InsightsAnalysisModelGate.choose(
            candidates: models.map { LLMConfig(baseURL: unreachable, model: $0) }, probe: probe
        )
        return (decision, probe.calls)
    }

    private func model(_ decision: InsightsAnalysisModelGate.Decision) -> String? {
        if case .run(let llm) = decision { return llm.model }
        return nil
    }

    func testGateRunsOnAResidentModelAndAsksOnce() async {
        let (decision, calls) = await choose(["phi4-mini", "gemma4:26b"], loaded: .loaded(["gemma4:26b"]))
        XCTAssertEqual(model(decision), "gemma4:26b", "picks the resident candidate, not the first")
        XCTAssertEqual(calls, 1)
    }

    func testGateDefersWhenAnotherModelIsResident() async {
        let (decision, _) = await choose(["phi4-mini"], loaded: .loaded(["gemma4:26b"]))
        XCTAssertEqual(decision, .deferred(.modelWouldEvict(analysisModel: "phi4-mini", residentModels: ["gemma4:26b"])))
    }

    func testGateRunsWhenNothingIsLoaded() async {
        var (decision, _) = await choose(["phi4-mini"], loaded: .loaded([]))
        XCTAssertEqual(model(decision), "phi4-mini")
        (decision, _) = await choose(["phi4-mini"], loaded: .notRunning)
        XCTAssertEqual(model(decision), "phi4-mini")
        (decision, _) = await choose(["phi4-mini"], loaded: .notOllama)
        XCTAssertEqual(model(decision), "phi4-mini")
    }

    func testGateFailsClosedWhenOllamaDoesNotAnswer() async {
        let (decision, _) = await choose(["gemma4:26b"], loaded: .unknown)
        XCTAssertEqual(decision, .deferred(.ollamaUnreadable))
    }

    func testGateNeverAsksAboutAHostedEndpoint() async {
        let probe = FakeProbe(["gemma4:26b"])
        let decision = await InsightsAnalysisModelGate.choose(
            candidates: [LLMConfig(baseURL: "https://api.example.com/v1", model: "big")], probe: probe
        )
        XCTAssertEqual(model(decision), "big")
        XCTAssertEqual(probe.calls, 0)
    }

    func testModelNamesMatchAcrossSpellingsButNotTags() async {
        let gate = InsightsAnalysisModelGate.self
        XCTAssertEqual(gate.normalizedModel("phi4-mini"), "phi4-mini:latest")
        XCTAssertEqual(gate.normalizedModel("registry.ollama.ai/library/gemma4:26b"), "gemma4:26b")
        XCTAssertEqual(gate.normalizedModel("library/Gemma4:26B"), "gemma4:26b")
        XCTAssertEqual(gate.normalizedModel("hf.co/org/model"), "hf.co/org/model:latest")
        XCTAssertNotEqual(gate.normalizedModel("gemma4:26b-mlx"), gate.normalizedModel("gemma4:26b"))
        var (decision, _) = await choose(["phi4-mini"], loaded: .loaded(["registry.ollama.ai/library/phi4-mini:latest"]))
        XCTAssertEqual(model(decision), "phi4-mini")
        (decision, _) = await choose(["gemma4:26b"], loaded: .loaded(["gemma4:26b-mlx"]))
        XCTAssertEqual(decision, .deferred(.modelWouldEvict(analysisModel: "gemma4:26b", residentModels: ["gemma4:26b-mlx"])))
    }

    func testPSInterpretation() {
        let ok = Data(#"{"models":[{"name":"gemma4:26b","model":"gemma4:26b"}]}"#.utf8)
        XCTAssertEqual(OllamaPSProbe.interpret(status: 200, data: ok), .loaded(["gemma4:26b", "gemma4:26b"]))
        XCTAssertEqual(OllamaPSProbe.interpret(status: 200, data: Data("<html>".utf8)), .unknown)
        XCTAssertEqual(OllamaPSProbe.interpret(status: 404, data: Data()), .notOllama)
        XCTAssertEqual(OllamaPSProbe.interpret(status: 500, data: Data()), .unknown)
        XCTAssertEqual(OllamaPSProbe.interpret(status: nil, data: Data()), .unknown)
    }

    func testPSProbeOnAClosedPortReportsNotRunning() async {
        // Port 9 (discard) has no listener: connection refused, never Ollama.
        let answer = await OllamaPSProbe(timeout: 2).residency(baseURL: unreachable)
        XCTAssertEqual(answer, .notRunning)
    }

    func testPSParsing() {
        let body = #"{"models":[{"name":"gemma4:26b","model":"gemma4:26b","size":18300000000}]}"#
        XCTAssertEqual(OllamaPSProbe.parse(Data(body.utf8)), ["gemma4:26b", "gemma4:26b"])
        XCTAssertEqual(OllamaPSProbe.parse(Data(#"{"models":[]}"#.utf8)), [])
        XCTAssertNil(OllamaPSProbe.parse(Data("not json".utf8)))
    }

    func testPSProbeNeverCallsANonLoopbackHost() async {
        let answer = await OllamaPSProbe(timeout: 0.1).residency(baseURL: "https://api.example.com/v1")
        XCTAssertEqual(answer, .unknown)
    }

    // MARK: Config resolution

    private func appModesConfig(defaultMode: String) -> VoxConfig {
        var config = VoxConfig()
        config.llm = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        config.modes.append(ModeDefinition(name: "Quick", kind: .llm, prompt: "Edit.", model: "phi4-mini"))
        config.modes.append(ModeDefinition(name: "Big", kind: .llm, prompt: "Edit.", model: "gemma4:26b"))
        config.defaultMode = defaultMode
        config.insights = InsightsConfig(llmAnalysis: true)
        return config
    }

    func testDefaultSourceIsTheDictationModel() {
        var config = appModesConfig(defaultMode: "Big")
        XCTAssertEqual(config.insightsSettings.modelSource, .dictation)
        XCTAssertEqual(config.insightsAnalysisLLM.model, "gemma4:26b")
        // An existing override keeps working: it reads as custom.
        config.insights?.analysisLLM = AnalysisLLMOverride(model: "qwen3:14b")
        XCTAssertEqual(config.insightsSettings.modelSource, .custom)
        XCTAssertEqual(config.insightsAnalysisCandidates.map(\.model), ["qwen3:14b"])
        // Choosing "Same as dictation" wins over the stored override.
        config.insights?.analysisModelSource = .dictation
        XCTAssertEqual(config.insightsAnalysisLLM.model, "gemma4:26b")
    }

    /// Review blocker: a raw default with an LLM app mode (or a menu-bar
    /// pick) on gemma. Ollama has gemma loaded; analysis must use it.
    func testNonLLMDefaultWithAnAppModeUsesTheResidentModel() async {
        let config = appModesConfig(defaultMode: "raw")
        XCTAssertTrue(config.insightsAnalysisCandidates.map(\.model).contains("gemma4:26b"))
        let decision = await InsightsAnalysisModelGate.choose(
            candidates: config.insightsAnalysisCandidates, probe: FakeProbe(["gemma4:26b"])
        )
        XCTAssertEqual(model(decision), "gemma4:26b")
    }

    /// Review blocker: a phi4 default with gemma only through an app rule.
    func testPhi4DefaultWithAGemmaAppModeNeverLoadsPhi4OverGemma() async {
        let config = appModesConfig(defaultMode: "Quick")
        XCTAssertEqual(config.insightsAnalysisLLM.model, "phi4-mini")
        let decision = await InsightsAnalysisModelGate.choose(
            candidates: config.insightsAnalysisCandidates, probe: FakeProbe(["gemma4:26b"])
        )
        XCTAssertEqual(model(decision), "gemma4:26b")
    }

    /// A menu-bar pick or another Ollama client loaded a model no mode
    /// uses: nothing Vox would analyze with is resident, so it waits.
    func testAForeignResidentModelDefers() async {
        let config = appModesConfig(defaultMode: "Quick")
        let decision = await InsightsAnalysisModelGate.choose(
            candidates: config.insightsAnalysisCandidates, probe: FakeProbe(["llama3.3:70b"])
        )
        XCTAssertEqual(decision, .deferred(.modelWouldEvict(analysisModel: "phi4-mini", residentModels: ["llama3.3:70b"])))
    }

    func testCustomModelWaitsForItsOwnResidency() async {
        var config = appModesConfig(defaultMode: "raw")
        config.insights?.analysisLLM = AnalysisLLMOverride(model: "phi4-mini")
        let decision = await InsightsAnalysisModelGate.choose(
            candidates: config.insightsAnalysisCandidates, probe: FakeProbe(["gemma4:26b"])
        )
        XCTAssertEqual(decision, .deferred(.modelWouldEvict(analysisModel: "phi4-mini", residentModels: ["gemma4:26b"])))
    }

    func testDictationSourceNeverFollowsAModeToANewHost() {
        var config = VoxConfig()
        config.llm = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        config.modes.append(
            ModeDefinition(name: "Hosted", kind: .llm, prompt: "Edit.", model: "big", baseURL: "https://api.example.com/v1")
        )
        config.defaultMode = "Hosted"
        XCTAssertEqual(config.insightsAnalysisCandidates.map(\.baseURL), [unreachable])
        XCTAssertEqual(config.insightsAnalysisLLM.model, "phi4-mini")
    }

    func testModelSourceConfigKey() throws {
        var config = VoxConfig()
        try ConfigKeys.set("insights.analysis_model_source", to: "custom", in: &config)
        XCTAssertEqual(config.insights?.analysisModelSource, .custom)
        XCTAssertEqual(try ConfigKeys.get("insights.analysis_model_source", from: config), "custom")
        XCTAssertThrowsError(try ConfigKeys.set("insights.analysis_model_source", to: "phi", in: &config))
    }

    // MARK: Queue

    func testDrainsEveryBatchWhenSafe() async {
        queue.start()
        let result = await queue.drain()
        XCTAssertEqual(result, .nothingToDo)
        XCTAssertEqual(work.batches, 3)
        XCTAssertEqual(queue.state, .idle)
    }

    func testNotScheduledMeansNoDrain() async {
        let result = await queue.drain()
        XCTAssertEqual(result, .nothingToDo)
        XCTAssertEqual(work.batches, 0)
    }

    func testWaitsOutTheQuietPeriodAfterADictation() async {
        queue.start()
        queue.dictationWillStart()
        XCTAssertEqual(queue.state, .waiting([.dictating]))
        var result = await queue.drain()
        XCTAssertEqual(result, .deferred([.dictating]))
        queue.dictationDidFinish()
        XCTAssertEqual(wakes.armed?.seconds, 121, "wakes itself just after the quiet period")
        clock.now += 60
        result = await queue.drain()
        XCTAssertEqual(result, .deferred([.recentDictation(secondsLeft: 60)]))
        XCTAssertEqual(work.batches, 0)
        clock.now += 61
        result = await queue.drain()
        XCTAssertEqual(result, .nothingToDo)
        XCTAssertEqual(work.batches, 3)
    }

    func testADictationStartingPausesTheBatchInFlight() async {
        queue.start()
        work.holdBatches = true
        let draining = Task { await queue.drain() }
        while work.gate == nil { await Task.yield() }
        queue.dictationWillStart()
        let result = await draining.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(queue.state, .waiting([.dictating]))
        XCTAssertEqual(work.pending, 25, "the cancelled batch left its rows pending")
    }

    func testMemoryPressureStopsTheBatchAndNormalResumes() async {
        queue.start()
        work.holdBatches = true
        let draining = Task { await queue.drain() }
        while work.gate == nil { await Task.yield() }
        queue.memoryPressureChanged(.warning)
        let result = await draining.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(queue.state, .waiting([.memoryPressure]))
        let waiting = await queue.drain()
        XCTAssertEqual(waiting, .deferred([.memoryPressure]))
        work.holdBatches = false
        queue.memoryPressureChanged(.normal)
        let resumed = await queue.drain()
        XCTAssertEqual(resumed, .nothingToDo)
        XCTAssertEqual(work.pending, 0)
    }

    func testSystemMemoryAndHeadroomAreCheckedBeforeEachDrain() async {
        queue.start()
        conditions.value.availableMemoryBytes = 512 << 20
        var result = await queue.drain()
        XCTAssertEqual(result, .deferred([.lowMemory]))
        conditions.value.availableMemoryBytes = 16 << 30
        conditions.value.memoryPressure = .critical
        result = await queue.drain()
        XCTAssertEqual(result, .deferred([.memoryPressure]))
        XCTAssertEqual(work.batches, 0)
        XCTAssertEqual(probe.calls, 0, "Ollama isn't asked while something else is in the way")
    }

    func testDefersAModelThatWouldEvictAResidentOne() async {
        work.candidates = [LLMConfig(baseURL: unreachable, model: "phi4-mini")]
        queue.start()
        let result = await queue.drain()
        XCTAssertEqual(result, .deferred([.modelWouldEvict(analysisModel: "phi4-mini", residentModels: ["gemma4:26b"])]))
        XCTAssertEqual(work.batches, 0)
        XCTAssertEqual(work.pending, 25)
        // Once Ollama has nothing loaded, nothing can be evicted.
        probe.loaded = []
        let later = await queue.drain()
        XCTAssertEqual(later, .nothingToDo)
        XCTAssertEqual(Set(work.usedModels), ["phi4-mini"])
    }

    func testBatchesRunOnTheModelTheGatePicked() async {
        work.candidates = ["phi4-mini", "gemma4:26b"].map { LLMConfig(baseURL: unreachable, model: $0) }
        queue.start()
        _ = await queue.drain()
        XCTAssertEqual(Set(work.usedModels), ["gemma4:26b"])
    }

    func testAMemoryWarningDuringTheProbeStillStopsTheBatch() async {
        let conditions = conditions!
        probe.duringCall = { conditions.value.memoryPressure = .warning }
        queue.start()
        let result = await queue.drain()
        XCTAssertEqual(result, .deferred([.memoryPressure]))
        XCTAssertEqual(work.batches, 0)
    }

    func testStoppingAManualRunDoesNotWakeTheQueue() async {
        queue.start()
        let before = wakes.requests.count
        let result = await queue.runManual { _ in .cancelled }
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(wakes.requests.count, before)
    }

    func testOllamaNotAnsweringDefers() async {
        probe.answer = .unknown
        queue.start()
        let result = await queue.drain()
        XCTAssertEqual(result, .deferred([.ollamaUnreadable]))
        XCTAssertEqual(work.batches, 0)
    }

    func testADeferredQuietPeriodRearmsItsWakeUp() async {
        queue.start()
        queue.dictationWillStart()
        queue.dictationDidFinish()
        // Memory back to normal pokes the queue, replacing the quiet-period wake-up.
        queue.memoryPressureChanged(.normal)
        XCTAssertEqual(wakes.armed?.seconds, 0)
        clock.now += 30
        let result = await queue.drain()
        XCTAssertEqual(result, .deferred([.recentDictation(secondsLeft: 90)]))
        XCTAssertEqual(wakes.armed?.seconds, 91)
        XCTAssertEqual(wakes.requests.filter { !$0.cancelled }.count, 1, "the earlier wake-ups are cancelled")
    }

    func testSystemShouldDeferStopsBetweenBatches() async {
        queue.start()
        scheduler.shouldDefer = true
        let result = await queue.drain()
        XCTAssertEqual(result, .deferred([.systemBusy]))
        XCTAssertEqual(work.batches, 1)
        XCTAssertEqual(queue.state, .waiting([.systemBusy]))
    }

    func testABatchWithNoProgressStopsDraining() async {
        queue.start()
        work.outcome = .failed
        let result = await queue.drain()
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(work.batches, 1, "no hammering a dead endpoint")
    }

    func testSchedulerActivityReportsDeferral() async {
        queue.start()
        conditions.value.memoryPressure = .warning
        let deferred = await scheduler.fire()
        XCTAssertEqual(deferred, true)
        conditions.value.memoryPressure = .normal
        let finished = await scheduler.fire()
        XCTAssertEqual(finished, false)
        XCTAssertEqual(work.pending, 0)
    }

    func testStopInvalidatesTheActivityAndCancels() async {
        queue.start()
        queue.stop()
        XCTAssertEqual(scheduler.invalidated, 1)
        XCTAssertFalse(queue.isScheduled)
        let result = await queue.drain()
        XCTAssertEqual(result, .nothingToDo)
        XCTAssertEqual(work.batches, 0)
    }

    func testManualRunSkipsTheQuietPeriodButNotADictation() async {
        queue.dictationWillStart()
        var ran = false
        var result = await queue.runManual { _ in ran = true; return .finished }
        XCTAssertEqual(result, .deferred([.dictating]))
        XCTAssertFalse(ran)
        queue.dictationDidFinish()
        result = await queue.runManual { _ in ran = true; return .finished }
        XCTAssertEqual(result, .drained)
        XCTAssertTrue(ran)
    }

    func testManualRunStillHonoursTheModelGate() async {
        work.candidates = [LLMConfig(baseURL: unreachable, model: "phi4-mini")]
        let result = await queue.runManual { _ in XCTFail("must not run"); return .finished }
        XCTAssertEqual(result, .deferred([.modelWouldEvict(analysisModel: "phi4-mini", residentModels: ["gemma4:26b"])]))
    }

    func testStateChangesAreReported() async {
        var states: [InsightsAnalysisQueue.State] = []
        queue.onStateChange = { states.append($0) }
        queue.start()
        conditions.value.lowPowerMode = true
        _ = await queue.drain()
        conditions.value.lowPowerMode = false
        _ = await queue.drain()
        XCTAssertEqual(states.first, .waiting([.lowPowerMode]))
        XCTAssertTrue(states.contains(.running))
        XCTAssertEqual(states.last, .idle)
    }
}
