import XCTest

@testable import VoxKit

// Everything here runs on fakes: no Ollama (the probe is a stub and every
// endpoint is an unreachable port), no system state, no real clock.

private let unreachable = "http://127.0.0.1:9/v1"

private final class FakeProbe: OllamaLoadedModelsProbe, @unchecked Sendable {
    var loaded: [String]?
    private(set) var calls = 0
    init(_ loaded: [String]?) { self.loaded = loaded }
    func loadedModels(baseURL: String) async -> [String]? {
        calls += 1
        return loaded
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
    var analysis = LLMConfig(baseURL: unreachable, model: "gemma4:26b")
    var dictation: LLMConfig? = LLMConfig(baseURL: unreachable, model: "gemma4:26b")
    var batches = 0
    var outcome: AnalysisBatchOutcome = .finished
    /// When set, a batch waits here until resumed or cancelled.
    var gate: CheckedContinuation<Void, Never>?
    var holdBatches = false

    init(pending: Int) { self.pending = pending }

    var hasPendingAnalysis: Bool { pending > 0 }
    func analysisModels() -> (analysis: LLMConfig, dictation: LLMConfig?) { (analysis, dictation) }
    func runAnalysisBatch() async -> AnalysisBatchOutcome {
        batches += 1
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
    var sleeps: [TimeInterval] = []
}

@MainActor
final class InsightsAnalysisQueueTests: XCTestCase {
    private var work: FakeWork!
    private var probe: FakeProbe!
    private var conditions: FakeConditions!
    private var scheduler: FakeScheduler!
    private var clock: Clock!
    private var queue: InsightsAnalysisQueue!

    override func setUp() async throws {
        work = FakeWork(pending: 25)
        probe = FakeProbe(["gemma4:26b"])
        conditions = FakeConditions()
        scheduler = FakeScheduler()
        clock = Clock()
        let clock = clock!
        queue = InsightsAnalysisQueue(
            work: work, conditions: conditions, probe: probe, scheduler: scheduler,
            now: { clock.now },
            // Records the wake-up and parks until cancelled, so the only
            // drains are the ones a test runs itself.
            sleep: { seconds in
                clock.sleeps.append(seconds)
                try? await Task.sleep(nanoseconds: 3_600 * 1_000_000_000)
            }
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

    // MARK: Model gate

    func testGateDefersASeparateModelThatWouldEvictTheLoadedDictationModel() async {
        let analysis = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        let dictation = LLMConfig(baseURL: "http://localhost:9/v1", model: "gemma4:26b")
        let decision = await InsightsAnalysisModelGate.decide(
            analysis: analysis, dictation: dictation, probe: FakeProbe(["gemma4:26b"])
        )
        XCTAssertEqual(decision, .deferred(analysisModel: "phi4-mini", dictationModel: "gemma4:26b"))
    }

    func testGateRunsWhenNothingWouldBeEvicted() async {
        let analysis = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        let dictation = LLMConfig(baseURL: unreachable, model: "gemma4:26b")
        // Dictation model not loaded: nothing to evict.
        var decision = await InsightsAnalysisModelGate.decide(analysis: analysis, dictation: dictation, probe: FakeProbe([]))
        XCTAssertEqual(decision, .run)
        // Analysis model already resident (tag added by Ollama).
        decision = await InsightsAnalysisModelGate.decide(
            analysis: analysis, dictation: dictation, probe: FakeProbe(["gemma4:26b", "phi4-mini:latest"])
        )
        XCTAssertEqual(decision, .run)
        // Not Ollama (or down): /api/ps unreadable.
        decision = await InsightsAnalysisModelGate.decide(analysis: analysis, dictation: dictation, probe: FakeProbe(nil))
        XCTAssertEqual(decision, .run)
    }

    func testGateNeverAsksOllamaForTheSameModelOrAnotherServer() async {
        let probe = FakeProbe(["gemma4:26b"])
        let dictation = LLMConfig(baseURL: unreachable, model: "gemma4:26b")
        var decision = await InsightsAnalysisModelGate.decide(
            analysis: LLMConfig(baseURL: unreachable, model: "gemma4:26b"), dictation: dictation, probe: probe
        )
        XCTAssertEqual(decision, .run)
        decision = await InsightsAnalysisModelGate.decide(
            analysis: LLMConfig(baseURL: "http://127.0.0.1:8/v1", model: "phi4-mini"), dictation: dictation, probe: probe
        )
        XCTAssertEqual(decision, .run)
        decision = await InsightsAnalysisModelGate.decide(
            analysis: LLMConfig(baseURL: "https://api.example.com/v1", model: "phi4-mini"), dictation: dictation, probe: probe
        )
        XCTAssertEqual(decision, .run)
        XCTAssertEqual(probe.calls, 0)
    }

    func testPSParsing() {
        let body = #"{"models":[{"name":"gemma4:26b","model":"gemma4:26b","size":18300000000}]}"#
        XCTAssertEqual(OllamaPSProbe.parse(Data(body.utf8)), ["gemma4:26b"])
        XCTAssertEqual(OllamaPSProbe.parse(Data(#"{"models":[]}"#.utf8)), [])
        XCTAssertNil(OllamaPSProbe.parse(Data("not json".utf8)))
    }

    func testPSProbeNeverCallsANonLoopbackHost() async {
        let names = await OllamaPSProbe(timeout: 0.1).loadedModels(baseURL: "https://api.example.com/v1")
        XCTAssertNil(names)
    }

    // MARK: Config resolution

    func testDefaultSourceIsTheDictationModel() {
        var config = VoxConfig()
        config.llm = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        config.modes.append(ModeDefinition(name: "Big", kind: .llm, prompt: "Edit.", model: "gemma4:26b"))
        config.defaultMode = "Big"
        config.insights = InsightsConfig(llmAnalysis: true)
        XCTAssertEqual(config.insightsSettings.modelSource, .dictation)
        XCTAssertEqual(config.insightsAnalysisLLM.model, "gemma4:26b")
        // An existing override keeps working: it reads as custom.
        config.insights?.analysisLLM = AnalysisLLMOverride(model: "qwen3:14b")
        XCTAssertEqual(config.insightsSettings.modelSource, .custom)
        XCTAssertEqual(config.insightsAnalysisLLM.model, "qwen3:14b")
        // Choosing "Same as dictation" wins over the stored override.
        config.insights?.analysisModelSource = .dictation
        XCTAssertEqual(config.insightsAnalysisLLM.model, "gemma4:26b")
    }

    func testDictationSourceNeverFollowsADefaultModeToANewHost() {
        var config = VoxConfig()
        config.llm = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        config.modes.append(
            ModeDefinition(name: "Hosted", kind: .llm, prompt: "Edit.", model: "big", baseURL: "https://api.example.com/v1")
        )
        config.defaultMode = "Hosted"
        XCTAssertEqual(config.insightsAnalysisLLM.baseURL, unreachable)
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
        let before = clock.sleeps.count
        queue.dictationDidFinish()
        for _ in 0..<1_000 where clock.sleeps.count == before { await Task.yield() }
        XCTAssertEqual(clock.sleeps.last, 121, "wakes itself just after the quiet period")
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

    func testDefersAModelThatWouldEvictTheDictationModel() async {
        work.analysis = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        queue.start()
        let result = await queue.drain()
        XCTAssertEqual(result, .deferred([.modelWouldEvict(analysisModel: "phi4-mini", dictationModel: "gemma4:26b")]))
        XCTAssertEqual(work.batches, 0)
        XCTAssertEqual(work.pending, 25)
        // Once the dictation model is gone, nothing can be evicted.
        probe.loaded = []
        let later = await queue.drain()
        XCTAssertEqual(later, .nothingToDo)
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
        var result = await queue.runManual { ran = true; return .finished }
        XCTAssertEqual(result, .deferred([.dictating]))
        XCTAssertFalse(ran)
        queue.dictationDidFinish()
        result = await queue.runManual { ran = true; return .finished }
        XCTAssertEqual(result, .drained)
        XCTAssertTrue(ran)
    }

    func testManualRunStillHonoursTheModelGate() async {
        work.analysis = LLMConfig(baseURL: unreachable, model: "phi4-mini")
        let result = await queue.runManual { XCTFail("must not run"); return .finished }
        XCTAssertEqual(result, .deferred([.modelWouldEvict(analysisModel: "phi4-mini", dictationModel: "gemma4:26b")]))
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
