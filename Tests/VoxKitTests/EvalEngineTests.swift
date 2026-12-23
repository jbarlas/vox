import XCTest

@testable import VoxKit

// Synthetic transcripts only. Nothing here reaches Ollama: the probe,
// model control and chat client are fakes, and every endpoint is :9.

final class EvalScoringTests: XCTestCase {
    func testIdenticalOutputScoresFullAndClean() {
        let ideal = "Ship the build on Thursday at 4:30."
        let score = EvalScoring.score(raw: "um ship the build on thursday at four thirty", output: ideal, ideal: ideal)
        XCTAssertEqual(score.similarity, 1)
        XCTAssertEqual(score.errorCount, 0)
        XCTAssertEqual(score.fillersLeft, 0)
    }

    func testNormalizedNumbersStillMatch() {
        let score = EvalScoring.score(
            raw: "meet at four thirty", output: "Meet at four thirty.", ideal: "Meet at 4:30.", outputGuard: nil
        )
        XCTAssertEqual(score.similarity, 1, accuracy: 0.001)
        XCTAssertEqual(score.lostEntities, [])
    }

    func testDroppedClauseIsLostContent() {
        let ideal = "Push the fix tonight, then email the release notes to the whole team."
        let score = EvalScoring.score(
            raw: "push the fix tonight then email the release notes to the whole team",
            output: "Push the fix tonight.", ideal: ideal, outputGuard: nil
        )
        XCTAssertEqual(score.lostContent.count, 1)
        XCTAssertTrue(score.lostContent[0].contains("release notes"))
        XCTAssertLessThan(score.similarity, 0.5)
    }

    // The comma-less "sorry" repair: the speaker took "Tuesday" back.
    func testKeptRetractionIsCaught() {
        let raw = "move the demo to tuesday sorry wednesday afternoon"
        let ideal = "Move the demo to Wednesday afternoon."
        let kept = EvalScoring.score(
            raw: raw, output: "Move the demo to Tuesday sorry Wednesday afternoon.", ideal: ideal, outputGuard: nil
        )
        XCTAssertEqual(kept.keptRetractions, ["tuesday sorry"])
        let resolved = EvalScoring.score(raw: raw, output: ideal, ideal: ideal, outputGuard: nil)
        XCTAssertEqual(resolved.keptRetractions, [])
    }

    func testRespelledNameAndPathAreLostEntities() {
        let ideal = "Ask Priyanka to check config/vox-dev.json before the call."
        let score = EvalScoring.score(
            raw: "ask priyanka to check config slash vox dev dot json before the call",
            output: "Ask Priyanca to check config vox dev json before the call.", ideal: ideal, outputGuard: nil
        )
        XCTAssertEqual(Set(score.lostEntities), ["Priyanka", "config/vox-dev.json"])
    }

    func testSentenceStartIsNotAName() {
        let score = EvalScoring.score(raw: "thanks", output: "thanks. sounds good.", ideal: "Thanks. Sounds good.", outputGuard: nil)
        XCTAssertEqual(score.lostEntities, [])
    }

    func testVocabularyTermMustKeepItsSpelling() {
        let score = EvalScoring.score(
            raw: "open light switch", output: "Open light switch.", ideal: "Open Lightswitch.",
            outputGuard: nil, vocabulary: ["Lightswitch", "Zephyrine"]
        )
        XCTAssertEqual(score.lostTerms, ["Lightswitch"])
    }

    func testFillersLeftAreCountedButNotErrors() {
        let score = EvalScoring.score(
            raw: "um so uh the tests pass", output: "Um, the tests pass, uh.", ideal: "The tests pass.", outputGuard: nil
        )
        XCTAssertEqual(score.fillersLeft, 2)
        XCTAssertEqual(score.errorCount, 0)
    }

    func testGuardFailureIsAnError() {
        let raw = "can you tell me what the weather is like in the city tomorrow afternoon please"
        let score = EvalScoring.score(raw: raw, output: "Sure!", ideal: "Can you tell me what the weather is like in the city tomorrow afternoon?")
        XCTAssertNotNil(score.guardFailure)
        XCTAssertGreaterThanOrEqual(score.errorCount, 1)
    }
}

final class EvalGateTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func conditions(idle: TimeInterval?, locked: Bool? = false, power: Bool? = true) -> EvalConditions {
        EvalConditions(
            system: SystemConditions(availableMemoryBytes: 8 << 30, userIdleSeconds: idle), screenLocked: locked, onACPower: power
        )
    }

    func testScheduledNeedsTwentyMinutesAwayOrLock() {
        XCTAssertEqual(
            EvalGate.waitReasons(manual: false, dictating: false, lastDictationEnded: nil, now: now, conditions: conditions(idle: 300)),
            [.notAway(minutesLeft: 15)]
        )
        XCTAssertEqual(
            EvalGate.waitReasons(manual: false, dictating: false, lastDictationEnded: nil, now: now, conditions: conditions(idle: 1200)), []
        )
        XCTAssertEqual(
            EvalGate.waitReasons(manual: false, dictating: false, lastDictationEnded: nil, now: now, conditions: conditions(idle: 5, locked: true)), []
        )
    }

    func testUnknownIdleAndUnknownPowerFailClosed() {
        let reasons = EvalGate.waitReasons(
            manual: false, dictating: false, lastDictationEnded: nil, now: now, conditions: conditions(idle: nil, locked: nil, power: nil)
        )
        XCTAssertTrue(reasons.contains(.onBattery))
        XCTAssertTrue(reasons.contains(.notAway(minutesLeft: 20)))
    }

    func testReusesInsightsGates() {
        var hot = conditions(idle: 3600)
        hot.system.thermal = .serious
        hot.system.lowPowerMode = true
        let reasons = EvalGate.waitReasons(
            manual: false, dictating: true, lastDictationEnded: now.addingTimeInterval(-30), now: now, conditions: hot
        )
        XCTAssertTrue(reasons.contains(.analysis(.dictating)))
        XCTAssertTrue(reasons.contains(.analysis(.thermal)))
        XCTAssertTrue(reasons.contains(.analysis(.lowPowerMode)))
        var quiet = conditions(idle: 3600)
        quiet.system.availableMemoryBytes = 1 << 30
        XCTAssertEqual(
            EvalGate.waitReasons(manual: false, dictating: false, lastDictationEnded: now.addingTimeInterval(-30), now: now, conditions: quiet),
            [.analysis(.lowMemory), .analysis(.recentDictation(secondsLeft: 90))]
        )
    }

    func testManualSkipsSoftConditionsButNotDictation() {
        XCTAssertEqual(
            EvalGate.waitReasons(manual: true, dictating: false, lastDictationEnded: nil, now: now, conditions: conditions(idle: 1, power: false)), []
        )
        XCTAssertEqual(
            EvalGate.waitReasons(manual: true, dictating: true, lastDictationEnded: nil, now: now, conditions: conditions(idle: 1)),
            [.analysis(.dictating)]
        )
    }

    func testUnpluggingHeatOrAnAnalysisPassStopsAScheduledBatch() {
        XCTAssertFalse(EvalGate.mayContinue(manual: false, dictating: false, conditions: conditions(idle: 3600, power: false)))
        XCTAssertFalse(EvalGate.mayContinue(manual: false, dictating: false, conditions: conditions(idle: 3600, power: nil)))
        var lowPower = conditions(idle: 3600)
        lowPower.system.lowPowerMode = true
        XCTAssertFalse(EvalGate.mayContinue(manual: false, dictating: false, conditions: lowPower))
        var hot = conditions(idle: 3600)
        hot.system.thermal = .serious
        XCTAssertFalse(EvalGate.mayContinue(manual: false, dictating: false, conditions: hot))
        XCTAssertFalse(EvalGate.mayContinue(manual: false, dictating: false, analysisRunning: true, conditions: conditions(idle: 3600)))
        XCTAssertFalse(EvalGate.mayContinue(manual: true, dictating: false, analysisRunning: true, conditions: conditions(idle: 1)))
        // A manual run on battery carries on.
        XCTAssertTrue(EvalGate.mayContinue(manual: true, dictating: false, conditions: conditions(idle: 1, power: false)))
    }

    func testActivityStopsAScheduledBatch() {
        XCTAssertTrue(EvalGate.mayContinue(manual: false, dictating: false, conditions: conditions(idle: 1300)))
        XCTAssertFalse(EvalGate.mayContinue(manual: false, dictating: false, conditions: conditions(idle: 2)))
        XCTAssertFalse(EvalGate.mayContinue(manual: true, dictating: true, conditions: conditions(idle: 2)))
        XCTAssertTrue(EvalGate.mayContinue(manual: true, dictating: false, conditions: conditions(idle: 2)))
    }
}

final class EvalEngineTests: XCTestCase {
    struct FakeProbe: OllamaLoadedModelsProbe {
        let answer: OllamaResidency
        func residency(baseURL: String) async -> OllamaResidency { answer }
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T {
            get { lock.lock(); defer { lock.unlock() }; return _value }
            set { lock.lock(); _value = newValue; lock.unlock() }
        }
    }

    /// A pretend Ollama that holds `capacity` models: loads and requests
    /// evict the oldest. Records every load and unload, and whether the task
    /// making the call was cancelled.
    final class FakeControl: EvalModelControl, OllamaLoadedModelsProbe, @unchecked Sendable {
        let calls = Box<[String]>([])
        let cancelledCalls = Box<[String]>([])
        let resident = Box<[String]>([])
        let loadedConfigs = Box<[LLMConfig]>([])
        var capacity = 1
        /// Called on every probe, to change residency mid-batch.
        var onProbe: (@Sendable (FakeControl) -> Void)?

        func touch(_ model: String) {
            var names = resident.value
            guard !names.contains(model) else { return }
            names.append(model)
            while names.count > capacity { names.removeFirst() }
            resident.value = names
        }
        func load(_ llm: LLMConfig, model: String) async -> Bool {
            calls.value.append("load \(model)")
            if Task.isCancelled { cancelledCalls.value.append("load \(model)") }
            loadedConfigs.value.append(llm)
            touch(model)
            return true
        }
        func unload(_ llm: LLMConfig, model: String) async {
            calls.value.append("unload \(model)")
            if Task.isCancelled { cancelledCalls.value.append("unload \(model)") }
            resident.value.removeAll { $0 == model }
        }
        func residency(baseURL: String) async -> OllamaResidency {
            onProbe?(self)
            return .loaded(resident.value)
        }
    }

    struct FakeClient: ChatCompletionClient {
        let reply: @Sendable (ChatCompletionRequest) async throws -> String
        func complete(_ request: ChatCompletionRequest) async throws -> String { try await reply(request) }
    }

    var directory: URL!
    var paths: VoxPaths!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-eval-\(UUID().uuidString)")
        paths = VoxPaths(supportDirectory: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Smooth on an unreachable Ollama-port endpoint, plus one challenger.
    func config(challenger: EvalCandidate? = nil) -> VoxConfig {
        var config = VoxConfig()
        config.llm.baseURL = "http://127.0.0.1:9/v1"
        config.llm.onDeviceEndpoints = ["http://127.0.0.1:9"]
        config.llm.model = "small:1b"
        config.defaultMode = "smooth"
        if let challenger { config.evaluation = EvaluationConfig(candidates: [challenger]) }
        return config
    }

    @discardableResult
    func seedIdeals(_ count: Int, mode: String = "smooth") throws -> [GoldCase] {
        let store = GoldStore(paths: paths)
        var cases: [GoldCase] = []
        for index in 0..<count {
            let goldCase = GoldCase(
                id: UUID(), createdAt: Date(), revisedAt: Date().addingTimeInterval(Double(index)), revision: 1,
                raw: "um send the report number \(index) to the team", ideal: "Send report \(index) to the team.",
                source: .marked, mode: mode, app: nil, modelAtCapture: "small:1b", dictatedAt: nil
            )
            try store.save(goldCase, begunAt: EraseGeneration(paths: paths).capture())
            cases.append(goldCase)
        }
        return cases
    }

    /// `.loaded(names)` seeds the pretend Ollama (`control`); any other
    /// residency is a fixed answer.
    func engine(_ config: VoxConfig, residency: OllamaResidency, control: FakeControl = FakeControl(), reply: @escaping @Sendable (ChatCompletionRequest) async throws -> String) -> EvalEngine {
        let probe: OllamaLoadedModelsProbe
        if case .loaded(let names) = residency {
            control.resident.value = names
            control.capacity = max(1, names.count)
            probe = control
        } else {
            probe = FakeProbe(answer: residency)
        }
        return EvalEngine(
            paths: paths, config: config, probe: probe, control: control,
            clientFactory: { _ in
                FakeClient(reply: { request in
                    // A request loads its model, as Ollama does.
                    control.touch(request.model)
                    return try await reply(request)
                })
            }
        )
    }

    /// The ideal back for "small", a worse answer for anything else.
    static func reply(_ request: ChatCompletionRequest) -> String {
        let number = request.userText.components(separatedBy: " ").first { Int($0) != nil } ?? "?"
        return request.model.hasPrefix("small") ? "Send report \(number) to the team." : "Send the report."
    }

    func testLiveCandidateRunsOnResidentModelAndScores() async throws {
        try seedIdeals(3)
        let control = FakeControl()
        let report = await engine(config(), residency: .loaded(["small:1b"]), control: control, reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(report.ran, 3)
        XCTAssertEqual(report.swaps, 0)
        XCTAssertEqual(control.calls.value, [], "a resident model is never loaded or unloaded")
        let outputs = EvalResultsStore(paths: paths).allOutputs()
        XCTAssertEqual(outputs.count, 3)
        XCTAssertTrue(outputs.allSatisfy { $0.score?.similarity == 1 })
        XCTAssertEqual(EvalResultsStore(paths: paths).runHistory().count, 1)
    }

    func testManualRunNeverSwapsOutTheDictationModel() async throws {
        try seedIdeals(2)
        let control = FakeControl()
        let report = await engine(
            config(challenger: EvalCandidate(mode: "smooth", model: "big:8b")), residency: .loaded(["small:1b"]),
            control: control, reply: Self.reply
        ).runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(report.ran, 2, "only the live, resident candidate ran")
        XCTAssertEqual(report.skipped.count, 1)
        XCTAssertTrue(report.skipped[0].contains("runs when you're away"))
        XCTAssertEqual(control.calls.value, [])
    }

    func testDeepIdleSwapRestoresTheDictationModel() async throws {
        try seedIdeals(2)
        let control = FakeControl()
        let report = await engine(
            config(challenger: EvalCandidate(mode: "smooth", model: "big:8b")), residency: .loaded(["small:1b"]),
            control: control, reply: Self.reply
        ).runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: { true })
        XCTAssertEqual(report.ran, 4)
        XCTAssertEqual(report.swaps, 1)
        XCTAssertEqual(control.calls.value, ["load big:8b", "unload big:8b", "load small:1b"])
        XCTAssertEqual(report.restored, ["small:1b"])
        XCTAssertEqual(control.loadedConfigs.value.first?.keepAlive, EvalEngine.candidateKeepAlive, "a candidate loads with a short keep_alive")
        let outputs = EvalResultsStore(paths: paths).allOutputs().filter { $0.candidateKey.contains("big:8b") }
        XCTAssertEqual(outputs.filter { $0.cold == true }.count, 1, "the first request after a load is marked cold")
    }

    func testOwnerReturningStopsTheBatchAndStillRestores() async throws {
        try seedIdeals(4)
        let control = FakeControl()
        // One check before the first model, then one per request.
        let budget = Box(4)
        let report = await engine(
            config(challenger: EvalCandidate(mode: "smooth", model: "big:8b")), residency: .loaded(["small:1b"]),
            control: control, reply: Self.reply
        ).runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: {
            budget.value -= 1
            return budget.value >= 0
        })
        XCTAssertTrue(report.interrupted)
        XCTAssertEqual(report.ran, 3)
        XCTAssertEqual(control.calls.value, [], "it stopped before the swap, so nothing was loaded")
        XCTAssertEqual(EvalResultsStore(paths: paths).runHistory().last?.interrupted, true)
    }

    func testSwapCapLimitsModelLoads() async throws {
        try seedIdeals(1)
        var config = config()
        config.evaluation = EvaluationConfig(candidates: [
            EvalCandidate(mode: "smooth", model: "a:1b"), EvalCandidate(mode: "smooth", model: "b:1b"),
            EvalCandidate(mode: "smooth", model: "c:1b"),
        ])
        var engine = engine(config, residency: .loaded(["small:1b"]), reply: Self.reply)
        engine.maxSwaps = 2
        let report = await engine.runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: { true })
        XCTAssertEqual(report.swaps, 2)
        XCTAssertEqual(report.skipped.count, 1)
        XCTAssertTrue(report.skipped[0].contains("limit of 2"))
    }

    func testAModelLoadedIntoAnEmptyOllamaIsUnloadedAfter() async throws {
        try seedIdeals(1)
        let control = FakeControl()
        let config = config(challenger: EvalCandidate(mode: "smooth", model: "big:8b"))
        let big = try XCTUnwrap(EvalCandidates.resolve(config: config, prompts: [], modesWithIdeals: ["smooth"]).candidates.first { $0.model == "big:8b" })
        let report = await engine(config, residency: .loaded([]), control: control, reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, only: [big.key], shouldContinue: { true })
        XCTAssertEqual(report.ran, 1)
        XCTAssertEqual(control.calls.value, ["unload big:8b"], "the challenger goes")
        XCTAssertEqual(control.resident.value, [])
    }

    func testAnEmptyOllamaTakesOneModelWithoutSwaps() async throws {
        try seedIdeals(2)
        let control = FakeControl()
        let report = await engine(
            config(challenger: EvalCandidate(mode: "smooth", model: "big:8b")), residency: .loaded([]), control: control,
            reply: Self.reply
        ).runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(report.ran, 2, "only the first model (the live one) ran")
        XCTAssertEqual(report.skipped.count, 1)
        XCTAssertTrue(report.skipped[0].contains("big:8b"))
        XCTAssertEqual(control.calls.value, [], "the dictation model loaded into the empty Ollama stays")
        XCTAssertEqual(control.resident.value, ["small:1b"])
    }

    func testAnEmptyOllamaCountsAgainstTheSwapLimit() async throws {
        try seedIdeals(1)
        var config = config()
        config.evaluation = EvaluationConfig(candidates: [
            EvalCandidate(mode: "smooth", model: "a:1b"), EvalCandidate(mode: "smooth", model: "b:1b"),
        ])
        var engine = engine(config, residency: .loaded([]), reply: Self.reply)
        engine.maxSwaps = 1
        let report = await engine.runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: { true })
        XCTAssertEqual(report.swaps, 1, "the second model is a swap, the third is over the limit")
        XCTAssertEqual(report.skipped.count, 1)
        XCTAssertTrue(report.skipped[0].contains("limit of 1"))
    }

    func testResidencyIsCheckedAgainBeforeEachModel() async throws {
        var config = config()
        var notes = ModeDefinition.smooth
        notes.name = "notes"
        notes.model = "mail:3b"
        config.modes.append(notes)
        try seedIdeals(1)
        try seedIdeals(1, mode: "notes")
        let control = FakeControl()
        // Both models resident when the batch is planned; then the owner
        // dictates with another model, which pushes small:1b out.
        let probes = Box(0)
        control.onProbe = { ollama in
            probes.value += 1
            if probes.value == 3 { ollama.resident.value = ["mail:3b", "dictation:7b"] }
        }
        let report = await engine(config, residency: .loaded(["mail:3b", "small:1b"]), control: control, reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(report.ran, 1, "the second model was skipped, not loaded over the dictation model")
        XCTAssertTrue(report.skipped.contains { $0.contains("could unload") && $0.contains("dictation:7b") }, "\(report.skipped)")
        XCTAssertTrue(control.resident.value.contains("dictation:7b"))
    }

    func testACancelledBatchStillRestoresOutsideTheCancelledTask() async throws {
        try seedIdeals(3)
        let control = FakeControl()
        let started = Box(false)
        let engine = engine(
            config(challenger: EvalCandidate(mode: "smooth", model: "big:8b")), residency: .loaded(["small:1b"]),
            control: control,
            reply: { request in
                if request.model == "big:8b" {
                    started.value = true
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                }
                return Self.reply(request)
            }
        )
        let batch = Task { await engine.runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: { !Task.isCancelled }) }
        while !started.value { try await Task.sleep(nanoseconds: 5_000_000) }
        batch.cancel()  // A dictation starts.
        let report = await batch.value
        XCTAssertTrue(report.interrupted)
        XCTAssertEqual(control.calls.value, ["load big:8b", "unload big:8b", "load small:1b"])
        XCTAssertEqual(control.cancelledCalls.value, [], "cleanup ran in a task the cancellation didn't reach")
        XCTAssertEqual(control.resident.value, ["small:1b"])
        let big = EvalResultsStore(paths: paths).allOutputs().filter { $0.candidateKey.contains("big:8b") }
        XCTAssertEqual(big, [], "the cut-short request isn't filed as a failure")
        XCTAssertFalse(EvalResultsStore(paths: paths).allOutputs().contains { $0.error != nil })
    }

    func testAnInterruptedRequestStaysPending() async throws {
        try seedIdeals(1)
        let stop = Box(false)
        let engine = engine(config(), residency: .loaded(["small:1b"]), reply: { _ in
            stop.value = true  // The owner comes back while the request is out.
            throw VoxError.llm("cancelled")
        })
        let report = await engine.runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: { !stop.value })
        XCTAssertTrue(report.interrupted)
        XCTAssertEqual(report.failed, 0)
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs(), [])
        let again = await self.engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(again.ran, 1, "retried on the next run")
    }

    func testATimeoutIsRetriedWithBackoffThenCountsAsAFailure() async throws {
        let cases = try seedIdeals(1)
        let timeout = VoxError.llm(LLMFailureMessage.timeout(endpoint: "http://127.0.0.1:9/v1", seconds: 30))
        let clock = Box(Date(timeIntervalSince1970: 1_000_000))
        func run(_ reply: @escaping @Sendable (ChatCompletionRequest) async throws -> String) async -> EvalBatchReport {
            let at = clock.value
            return await engine(config(), residency: .loaded(["small:1b"]), reply: reply)
                .runBatch(trigger: .manual, allowSwaps: false, now: { at }, shouldContinue: { true })
        }
        func saved() -> EvalOutput? { EvalResultsStore(paths: paths).allOutputs().first }

        var report = await run { _ in throw timeout }
        XCTAssertEqual(report.failed, 0, "a timeout isn't the model's failure")
        XCTAssertEqual(report.retrying, 1)
        XCTAssertEqual(saved()?.attempts, 1)
        XCTAssertEqual(saved()?.awaitingRetry, true)
        let summary = EvalSummaries.summarize(
            candidates: engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply).candidates(cases: cases).candidates,
            cases: cases, outputs: EvalResultsStore(paths: paths).allOutputs(),
            fingerprint: engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply).fingerprints()
        )
        XCTAssertEqual(summary.first?.failed, 0, "nor shown as one while it waits")
        XCTAssertEqual(summary.first?.scored, 0)

        // Before the backoff: not asked again.
        clock.value += EvalRetry.delay(afterAttempt: 1) - 1
        report = await run { _ in XCTFail("asked before the backoff"); return "" }
        XCTAssertEqual(report.ran + report.retrying + report.failed, 0)

        // After it: a lost connection, then a timeout: the third attempt is final.
        clock.value += 1
        report = await run { _ in throw URLError(.networkConnectionLost) }
        XCTAssertEqual(report.retrying, 1)
        XCTAssertEqual(saved()?.attempts, 2)
        clock.value += EvalRetry.delay(afterAttempt: 2)
        report = await run { _ in throw timeout }
        XCTAssertEqual(report.failed, 1)
        XCTAssertEqual(report.retrying, 0)
        XCTAssertEqual(saved()?.attempts, 3)
        XCTAssertEqual(saved()?.awaitingRetry, false)
        clock.value += 86_400
        report = await run { _ in XCTFail("retried past the cap"); return "" }
        XCTAssertEqual(report.ran + report.failed, 0, "settled after \(EvalRetry.maxAttempts) attempts")
    }

    func testATransientFailureThatThenSucceedsIsScored() async throws {
        try seedIdeals(1)
        let at = Date(timeIntervalSince1970: 1_000_000)
        _ = await engine(config(), residency: .loaded(["small:1b"]), reply: { _ in throw URLError(.cannotConnectToHost) })
            .runBatch(trigger: .manual, allowSwaps: false, now: { at }, shouldContinue: { true })
        let later = at.addingTimeInterval(EvalRetry.delay(afterAttempt: 1))
        let report = await engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, now: { later }, shouldContinue: { true })
        XCTAssertEqual(report.ran, 1)
        let output = EvalResultsStore(paths: paths).allOutputs().first
        XCTAssertNotNil(output?.score)
        XCTAssertNil(output?.retryable)
    }

    func testAModelErrorIsFinalAtOnce() async throws {
        try seedIdeals(1)
        let at = Date(timeIntervalSince1970: 1_000_000)
        let report = await engine(config(), residency: .loaded(["small:1b"]), reply: { _ in
            throw VoxError.llm(LLMFailureMessage.httpStatus(400), detail: "model 'small:1b' not found")
        }).runBatch(trigger: .manual, allowSwaps: false, now: { at }, shouldContinue: { true })
        XCTAssertEqual(report.failed, 1)
        XCTAssertEqual(report.retrying, 0)
        let later = at.addingTimeInterval(86_400)
        let again = await engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, now: { later }, shouldContinue: { true })
        XCTAssertEqual(again.ran, 0, "a model's own error isn't retried")
    }

    func testWhichFailuresAreTransient() {
        let endpoint = "http://127.0.0.1:9/v1"
        XCTAssertTrue(EvalRetry.isTransient(VoxError.llm(LLMFailureMessage.timeout(endpoint: endpoint, seconds: 30))))
        XCTAssertTrue(EvalRetry.isTransient(VoxError.llm(LLMFailureMessage.unreachable(endpoint: endpoint))))
        XCTAssertTrue(EvalRetry.isTransient(URLError(.timedOut)))
        XCTAssertTrue(EvalRetry.isTransient(URLError(.networkConnectionLost)))
        for status in [408, 429, 500, 502, 503] {
            XCTAssertTrue(EvalRetry.isTransient(VoxError.llm(LLMFailureMessage.httpStatus(status))), "\(status)")
        }
        for status in [400, 401, 404, 422] {
            XCTAssertFalse(EvalRetry.isTransient(VoxError.llm(LLMFailureMessage.httpStatus(status))), "\(status)")
        }
        XCTAssertFalse(EvalRetry.isTransient(VoxError.llm(LLMFailureMessage.emptyResponse)))
        XCTAssertFalse(EvalRetry.isTransient(VoxError.llm(LLMFailureMessage.invalidResponse)))
        XCTAssertLessThan(EvalRetry.delay(afterAttempt: 1), EvalRetry.delay(afterAttempt: 2))
    }

    func testAnEvictedAppModeModelIsRestoredWithItsOwnSettings() async throws {
        var config = config(challenger: EvalCandidate(mode: "smooth", model: "big:8b"))
        // Raw by default; Mail's mode uses mail:3b with its own keep_alive.
        config.defaultMode = "raw"
        config.llm.keepAlive = "30m"
        var mail = ModeDefinition.smooth
        mail.name = "mailmode"
        mail.model = "mail:3b"
        config.modes.append(mail)
        try seedIdeals(1)
        let control = FakeControl()
        let report = await engine(config, residency: .loaded(["mail:3b"]), control: control, reply: Self.reply)
            .runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: { true })
        XCTAssertEqual(report.restored, ["mail:3b"])
        XCTAssertEqual(control.resident.value, ["mail:3b"])
        XCTAssertEqual(control.loadedConfigs.value.last?.keepAlive, "30m")
    }

    func testOffDeviceAndNonOllamaEndpointsAreSkipped() async throws {
        try seedIdeals(1)
        var remote = config()
        remote.llm.onDeviceEndpoints = nil
        remote.llm.baseURL = "http://127.0.0.1:4000/v1"
        let proxied = await engine(remote, residency: .loaded([]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(proxied.ran, 0)
        XCTAssertTrue(proxied.skipped[0].contains("only uses models on this Mac"))

        let notOllama = await engine(config(), residency: .notOllama, reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(notOllama.ran, 0)
        XCTAssertTrue(notOllama.skipped[0].contains("isn't Ollama"))
    }

    func testScoredOutputsGoStaleWhenAnIdealIsRevised() async throws {
        let cases = try seedIdeals(2)
        let engine = engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply)
        _ = await engine.runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        let again = await engine.runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(again.ran, 0, "nothing stale, nothing to run")

        var revised = cases[0]
        revised.ideal = "Send report 0 to the whole team."
        try GoldStore(paths: paths).save(revised, begunAt: EraseGeneration(paths: paths).capture())
        let third = await engine.runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(third.ran, 1)
    }

    func testFailedRequestIsFiledAsAnError() async throws {
        try seedIdeals(1)
        let report = await engine(config(), residency: .loaded([]), reply: { _ in throw VoxError.llm("boom") })
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(report.failed, 1)
        let output = try XCTUnwrap(EvalResultsStore(paths: paths).allOutputs().first)
        XCTAssertNil(output.score)
        XCTAssertEqual(output.error, "boom")
    }

    func testClearHistoryErasesResultsAndDropsAnInFlightBatch() async throws {
        try seedIdeals(1)
        let paths = self.paths!
        let report = await engine(config(), residency: .loaded([]), reply: { request in
            // History is cleared while the request is out.
            _ = try PrivateDataEraser(paths: paths).erase(.historyCleared)
            return "Send report 0 to the team."
        }).runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(report.ran, 1)
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs(), [], "a batch that began before the erase files nothing")

        try seedIdeals(1)
        _ = await engine(config(), residency: .loaded([]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertFalse(EvalResultsStore(paths: paths).allOutputs().isEmpty)
        _ = try PrivateDataEraser(paths: paths).erase(.historyCleared)
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs(), [])
        XCTAssertEqual(EvalResultsStore(paths: paths).runHistory(), [])
    }

    func testScoresGoStaleWhenInferenceOrScoringInputsChange() async throws {
        try seedIdeals(2)
        var config = config()
        _ = await engine(config, residency: .loaded(["small:1b"]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        func ran(_ config: VoxConfig) async -> Int {
            await engine(config, residency: .loaded(["small:1b"]), reply: Self.reply)
                .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true }).ran
        }
        let unchanged = await ran(config)
        XCTAssertEqual(unchanged, 0)
        config.llm.temperature = 0.7
        let warmer = await ran(config)
        XCTAssertEqual(warmer, 2, "a temperature change makes every score stale")
        let index = try XCTUnwrap(config.modes.firstIndex { $0.name == "smooth" })
        var guarded = config.modes[index].effectiveOutputGuard ?? .default
        guarded.enabled = !(guarded.enabled ?? true)
        config.modes[index].outputGuard = guarded
        let regarded = await ran(config)
        XCTAssertEqual(regarded, 2, "so does a guard change")
        config.vocabulary = ["Lightswitch"]
        let vocab = await ran(config)
        XCTAssertEqual(vocab, 2, "and the vocabulary it is scored with")
        // Status agrees with the engine.
        let current = engine(config, residency: .loaded(["small:1b"]), reply: Self.reply)
        let cases = GoldStore(paths: paths).cases()
        let summary = EvalSummaries.summarize(
            candidates: current.candidates(cases: cases).candidates, cases: cases,
            outputs: EvalResultsStore(paths: paths).allOutputs(), fingerprint: current.fingerprints()
        )
        XCTAssertEqual(summary.first?.scored, 2)
        config.llm.temperature = 0.1
        let stale = EvalSummaries.summarize(
            candidates: self.engine(config, residency: .loaded([]), reply: Self.reply).candidates(cases: cases).candidates,
            cases: cases, outputs: EvalResultsStore(paths: paths).allOutputs(),
            fingerprint: self.engine(config, residency: .loaded([]), reply: Self.reply).fingerprints()
        )
        XCTAssertEqual(stale.first?.scored, 0, "status doesn't show old settings' scores as current")
    }

    func testRemovingAnIdealDeletesItsOutputsAndAReAddedOneIsScoredAgain() async throws {
        let cases = try seedIdeals(2)
        let batch = engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply)
        _ = await batch.runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs().count, 2)
        try GoldStore(paths: paths).remove(cases[0].id)
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs().map(\.caseID), [cases[1].id], "its rewrite went with it")
        // Re-added with different text: revision 1 again, but not "current".
        var again = cases[0]
        again.ideal = "Send report 0 to everyone."
        try GoldStore(paths: paths).save(again, begunAt: EraseGeneration(paths: paths).capture())
        let rerun = await batch.runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(rerun.ran, 1)
        try GoldStore(paths: paths).removeAll()
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs(), [])
    }

    func testDeletingResultsDropsWhatARunningBatchWouldWrite() async throws {
        try seedIdeals(1)
        let paths = self.paths!
        let report = await engine(config(), residency: .loaded(["small:1b"]), reply: { request in
            // Delete results while the request is out.
            try EvalResultsStore(paths: paths).removeAll()
            return Self.reply(request)
        }).runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(report.ran, 1)
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs(), [])
        XCTAssertEqual(EvalResultsStore(paths: paths).runHistory(), [], "nor its run entry")
        // The ideals stay; a new batch files again.
        XCTAssertEqual(GoldStore(paths: paths).cases().count, 1)
        let next = await engine(config(), residency: .loaded(["small:1b"]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        XCTAssertEqual(next.ran, 1)
        XCTAssertEqual(EvalResultsStore(paths: paths).allOutputs().count, 1)
        XCTAssertEqual(EvalResultsStore(paths: paths).runHistory().count, 1)
    }

    func testAnOllamaCloudCandidateIsSkipped() async throws {
        try seedIdeals(1)
        let report = await engine(
            config(challenger: EvalCandidate(mode: "smooth", model: "gpt-oss:120b-cloud")), residency: .loaded(["small:1b"]),
            reply: Self.reply
        ).runBatch(trigger: .scheduled, allowSwaps: true, shouldContinue: { true })
        XCTAssertEqual(report.ran, 1)
        XCTAssertTrue(report.skipped.contains { $0.contains("ollama.com") }, "\(report.skipped)")
    }

    func testDictationMarker() throws {
        let activity = DictationActivity(paths: paths)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertFalse(activity.isActive())
        activity.markStarted()
        XCTAssertTrue(activity.isActive())
        XCTAssertFalse(activity.isActive(now: Date().addingTimeInterval(DictationActivity.staleAfter + 1)), "stale")
        activity.markFinished()
        XCTAssertFalse(activity.isActive())
        // A crashed app's marker: its pid is gone.
        activity.markStarted(pid: 999_999)
        XCTAssertFalse(activity.isActive())
    }

    func testOutputsFileIsPrivate() async throws {
        try seedIdeals(1)
        _ = await engine(config(), residency: .loaded([]), reply: Self.reply)
            .runBatch(trigger: .manual, allowSwaps: false, shouldContinue: { true })
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.privateData.evalOutputsFile.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
}

final class EvalCandidatesTests: XCTestCase {
    var directory: URL!
    var paths: VoxPaths!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-evalc-\(UUID().uuidString)")
        paths = VoxPaths(supportDirectory: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testPromptVersionsBecomeCandidatesWithTheirOwnKey() throws {
        let variant = PromptVariant(id: "smooth-v8", mode: "smooth", label: "Shorter prompt", prompt: "Edit the transcript lightly.")
        try PromptStore(paths: paths).save(variant)
        var config = VoxConfig()
        config.evaluation = EvaluationConfig(candidates: [
            EvalCandidate(mode: "smooth", prompt: "smooth-v8"),
            EvalCandidate(mode: "smooth"),  // the live one again: deduplicated
            EvalCandidate(mode: "nope"),
            EvalCandidate(mode: "smooth", prompt: "missing"),
        ])
        let (candidates, problems) = EvalCandidates.resolve(
            config: config, prompts: PromptStore(paths: paths).variants(), modesWithIdeals: ["smooth"]
        )
        XCTAssertEqual(candidates.count, 2)
        XCTAssertTrue(candidates[0].isLive)
        XCTAssertEqual(candidates[1].promptLabel, "Shorter prompt")
        XCTAssertEqual(candidates[1].mode.prompt, "Edit the transcript lightly.")
        XCTAssertFalse(candidates[1].isLive)
        XCTAssertNotEqual(candidates[0].key, candidates[1].key)
        XCTAssertEqual(problems.count, 2)
    }

    func testPromptHashCoversExamples() {
        let a = PromptVariant.hash(prompt: "p", examples: [ModeExample(input: "a", output: "A")])
        let b = PromptVariant.hash(prompt: "p", examples: [ModeExample(input: "a", output: "A.")])
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, PromptVariant.hash(prompt: "p", examples: [ModeExample(input: "a", output: "A")]))
    }

    func testInvalidPromptIDRefused() {
        XCTAssertThrowsError(try PromptStore(paths: paths).save(PromptVariant(id: "../x", mode: "smooth", label: "x", prompt: "p")))
    }

    func testScheduleConfigKey() throws {
        var config = VoxConfig()
        XCTAssertEqual(try ConfigKeys.get("evaluation.schedule", from: config), "while_away")
        try ConfigKeys.set("evaluation.schedule", to: "manual", in: &config)
        XCTAssertEqual(config.evaluation?.schedule, .manual)
        XCTAssertThrowsError(try ConfigKeys.set("evaluation.schedule", to: "hourly", in: &config))
    }
}

final class EvalRecommenderTests: XCTestCase {
    func candidate(_ model: String, prompt: String = "Current prompt", live: Bool) -> ResolvedCandidate {
        var config = VoxConfig()
        config.llm.model = model
        var resolved = EvalCandidates.live(config.mode(named: "smooth")!, config: config)
        resolved.promptLabel = prompt
        resolved.promptHash = prompt
        resolved.isLive = live
        return resolved
    }

    func summary(_ candidate: ResolvedCandidate, similarity: Double, errors: Int, scored: Int = 10, cases: Int = 10) -> EvalSummary {
        EvalSummary(
            candidate: candidate, cases: cases, scored: scored, failed: 0, errors: errors, meanSimilarity: similarity,
            p50LatencyMs: 900, coldLatencyMs: nil, lastRun: nil, scenarios: []
        )
    }

    func testNeedsFiveIdeals() {
        let recs = EvalRecommender.recommend([summary(candidate("a", live: true), similarity: 0.9, errors: 0, scored: 3, cases: 3)])
        XCTAssertEqual(recs.first?.kind, .needsData)
        XCTAssertTrue(recs.first!.message.contains("2 more ideals"))
    }

    func testRecommendsAModelOnlyWhenClearlyBetterAndNotWorseOnErrors() {
        let live = summary(candidate("a", live: true), similarity: 0.90, errors: 2)
        let better = summary(candidate("b", live: false), similarity: 0.95, errors: 1)
        let fluentButSloppy = summary(candidate("c", live: false), similarity: 0.97, errors: 5)
        let recs = EvalRecommender.recommend([live, better, fluentButSloppy])
        XCTAssertEqual(recs.first?.kind, .switchModel)
        XCTAssertEqual(recs.first?.best?.model, "b")
    }

    func testPromptChangeOnTheSameModelIsAReprompt() {
        let live = summary(candidate("a", live: true), similarity: 0.90, errors: 2)
        let reprompt = summary(candidate("a", prompt: "v8", live: false), similarity: 0.94, errors: 2)
        XCTAssertEqual(EvalRecommender.recommend([live, reprompt]).first?.kind, .reprompt)
    }

    func testWithinMarginKeepsTheLiveOne() {
        let live = summary(candidate("a", live: true), similarity: 0.90, errors: 1)
        let close = summary(candidate("b", live: false), similarity: 0.91, errors: 1)
        XCTAssertEqual(EvalRecommender.recommend([live, close]).first?.kind, .keep)
    }
}
