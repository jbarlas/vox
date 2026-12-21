import XCTest

@testable import VoxKit

private final class StubClient: ChatCompletionClient, @unchecked Sendable {
    var lastRequest: ChatCompletionRequest?
    var response = ""

    func complete(_ request: ChatCompletionRequest) async throws -> String {
        lastRequest = request
        return response
    }
}

/// Synthetic think-out-loud dictations shaped like real ones: a correction
/// mid-sentence, an abandoned idea, a list.
private enum Fixture {
    static let raw = "okay so um make a new folder in the 2025 budgets directory, or actually, sorry, "
        + "make a subfolder in the project directory we're working in for all of these versions, "
        + "and then uh create a sheet with one row per point and in the last column links back to the doc, "
        + "actually maybe we don't need a link, just the paragraphs, and then I'll share it"
    static let smoothed = "Make a subfolder in the project directory we're working in for all of these versions. "
        + "Then create a sheet with one row per point, and in the last column, just the paragraphs. "
        + "Then I'll share it."
}

final class SmoothModeTests: XCTestCase {
    private func runner(_ client: StubClient) -> ModeRunner {
        ModeRunner(llmConfig: .default, clientFactory: { _ in client })
    }

    // MARK: - Smooth definition

    func testSmoothIsABuiltInLLMModeWithExamplesAndALooserGuard() throws {
        let smooth = try XCTUnwrap(ModeDefinition.builtIns.first { $0.name == "smooth" })
        XCTAssertEqual(smooth.kind, .llm)
        XCTAssertNoThrow(try smooth.validate())
        XCTAssertGreaterThanOrEqual(smooth.examples?.count ?? 0, 3)
        XCTAssertTrue(smooth.prompt?.contains("<transcript>") ?? false)
        let smoothGuard = try XCTUnwrap(smooth.effectiveOutputGuard)
        XCTAssertLessThan(smoothGuard.minRatio, ModeOutputGuard.default.minRatio)
        // Every shipped example must itself pass the guard it teaches.
        for example in smooth.examples ?? [] {
            XCTAssertEqual(ModeOutputCheck.evaluate(raw: example.input, output: example.output, guard: smoothGuard), .ok, example.input)
        }
    }

    func testExamplesAreSentAsChatTurnsBeforeTheTranscript() async throws {
        let client = StubClient()
        client.response = Fixture.smoothed
        _ = try await runner(client).run(transcript: Fixture.raw, mode: .smooth)
        let request = try XCTUnwrap(client.lastRequest)
        XCTAssertEqual(request.priorTurns.count, ModeDefinition.smooth.examples?.count)
        XCTAssertTrue(request.priorTurns[0].user.hasPrefix("<transcript>"))
        XCTAssertEqual(request.userText, "<transcript>\(Fixture.raw)</transcript>")

        let body = try JSONSerialization.jsonObject(with: try LiteLLMClient.body(for: request)) as? [String: Any]
        let roles = (body?["messages"] as? [[String: String]])?.map { $0["role"] ?? "" }
        XCTAssertEqual(roles?.first, "system")
        XCTAssertEqual(roles?.last, "user")
        XCTAssertEqual(roles?.count, 2 + 2 * request.priorTurns.count)
        XCTAssertEqual(Array(roles?[1...2] ?? []), ["user", "assistant"])
    }

    func testBacktrackedOutputPassesTheSmoothGuard() async throws {
        let client = StubClient()
        client.response = Fixture.smoothed
        let result = try await runner(client).run(transcript: Fixture.raw, mode: .smooth)
        XCTAssertEqual(result.text, Fixture.smoothed)
    }

    // MARK: - Output guard / safety net

    func testRunawayOutputIsRejectedSoTheCallerFallsBackToRaw() async {
        let client = StubClient()
        client.response = "Sure! Here's a plan: " + String(repeating: "lots of extra words ", count: 30)
        do {
            _ = try await runner(client).run(transcript: Fixture.raw, mode: .smooth)
            XCTFail("expected rejection")
        } catch let error as VoxError {
            XCTAssertEqual(error.message, LLMFailureMessage.rejectedOutput)
            XCTAssertEqual(LLMFailureKind.classify(error), .rejectedOutput)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testOverShortOutputIsRejected() async {
        let client = StubClient()
        client.response = "Make a subfolder."
        do {
            _ = try await runner(client).run(transcript: Fixture.raw, mode: .instructionPrompt)
            XCTFail("expected rejection")
        } catch {
            XCTAssertEqual((error as? VoxError)?.message, LLMFailureMessage.rejectedOutput)
        }
    }

    func testGuardCanBeDisabledAndIsSkippedForEval() async throws {
        let client = StubClient()
        client.response = "Make a subfolder."
        var summarizer = ModeDefinition.instructionPrompt
        summarizer.outputGuard = .disabled
        XCTAssertNoThrow(try awaitResult { try await self.runner(client).run(transcript: Fixture.raw, mode: summarizer) })
        let unguarded = try await runner(client).run(transcript: Fixture.raw, mode: .smooth, applyOutputGuard: false)
        XCTAssertEqual(unguarded.text, "Make a subfolder.")
    }

    func testShortDictationsSkipTheRatioButNotTheAnswerCheck() {
        XCTAssertEqual(ModeOutputCheck.evaluate(raw: "um yeah okay", output: "Yeah.", guard: .default), .ok)
        if case .looksLikeAnswer = ModeOutputCheck.evaluate(raw: "what time is it", output: "Certainly! It's 3 PM.", guard: .default) {} else {
            XCTFail("an answer to a short question should be flagged")
        }
        XCTAssertEqual(
            ModeOutputCheck.evaluate(raw: "sure let's meet at three", output: "Sure, let's meet at 3.", guard: .default),
            .ok,
            "the speaker really said 'sure'"
        )
    }

    /// rev-vox-45 #1: filler before a phrase that is also an assistant opener
    /// must not make a correct cleanup look like an answer.
    func testLegitimateCleanupsStartingLikeAnAnswerPass() {
        let cases: [(String, String)] = [
            ("um sure", "Sure."),
            ("okay sure let's meet at three", "Sure, let's meet at 3."),
            ("um here's the plan for tomorrow, we ship the fix and then tell support about it", "Here's the plan for tomorrow: we ship the fix and then tell support about it."),
            ("so it seems like the build is broken again on the main branch after the merge", "It seems like the build is broken again on the main branch after the merge."),
            ("uh please provide the logs from the failing run so we can look at them", "Please provide the logs from the failing run so we can look at them."),
            ("um so the transcript view is broken when you scroll to the bottom of it", "The transcript view is broken when you scroll to the bottom of it."),
            ("uh you're welcome to join the call tomorrow if you have time", "You're welcome to join the call tomorrow if you have time."),
        ]
        for (raw, output) in cases {
            XCTAssertEqual(ModeOutputCheck.evaluate(raw: raw, output: output, guard: .default), .ok, raw)
            XCTAssertEqual(ModeOutputCheck.evaluate(raw: raw, output: output, guard: ModeDefinition.smooth.outputGuard!), .ok, raw)
        }
    }

    func testAssistantOpenersStillCaughtWhenTheSpeakerDidntSayThem() {
        XCTAssertFalse(ModeOutputCheck.evaluate(
            raw: "walk me through what we're building because I have some feedback",
            output: "I'd be happy to help! Could you share more details?",
            guard: .default
        ).isOK)
        XCTAssertFalse(ModeOutputCheck.evaluate(
            raw: "plan out the next steps based on everything we discussed so far today",
            output: "Certainly. Here are the next steps based on our discussion so far today.",
            guard: .default
        ).isOK)
    }

    func testOpenersMatchWholeWordsOnly() {
        XCTAssertTrue(ModeOutputCheck.startsWithWords("certainly not", "certainly"))
        XCTAssertFalse(ModeOutputCheck.startsWithWords("certainlyx", "certainly"))
        XCTAssertTrue(ModeOutputCheck.containsWords("well, you're welcome here", "you're welcome"))
        XCTAssertFalse(ModeOutputCheck.containsWords("uncertainly", "certainly"))
    }

    func testTranslationIntoAnUnspacedScriptSkipsTheRatio() {
        XCTAssertEqual(ModeOutputCheck.evaluate(
            raw: "hello how are you today my friend it has been a long time",
            output: "你好,你今天好吗,我的朋友,好久不见",
            guard: .default
        ), .ok)
    }

    func testRepliesToTinyDictationsAreCaught() {
        XCTAssertFalse(ModeOutputCheck.evaluate(raw: "Thank you.", output: "You're welcome! If you need any more help, feel free to ask.", guard: .default).isOK)
        XCTAssertFalse(ModeOutputCheck.evaluate(raw: ".", output: "It seems like your transcript is empty. Could you please provide the text?", guard: .default).isOK)
        XCTAssertTrue(ModeOutputCheck.evaluate(raw: "thanks so much", output: "Thanks so much.", guard: .default).isOK)
    }

    func testBulletSummaryOfALongDictationFailsTheSmoothGuard() {
        let raw = String(repeating: "we should look at the loading time of the model and keep the feature ", count: 12)
        let summary = String(repeating: "Check model loading time. ", count: 10)
        XCTAssertFalse(ModeOutputCheck.evaluate(raw: raw, output: summary, guard: ModeDefinition.smooth.outputGuard!).isOK)
    }

    func testThinkBlocksAndEchoedTagsAreStripped() {
        XCTAssertEqual(ModeRunner.stripArtifacts("<think>hmm</think>\n\nDone."), "Done.")
        XCTAssertEqual(ModeRunner.stripArtifacts("<transcript>Done.</transcript>"), "Done.")
    }

    func testRejectedOutputShowsInTheHUDWithRawFallback() {
        let error = VoxError.llm(LLMFailureMessage.rejectedOutput, detail: "too short (20% of the raw words)")
        let phase = HUDStateMachine.phase(for: Delivery(
            destination: .autoPaste, transcriptIsEmpty: false, mode: "smooth", usedLLM: true, modeError: error
        ))
        guard case .failed(let failure) = phase else { return XCTFail("\(phase)") }
        XCTAssertEqual(failure.title, "LLM output looked wrong")
        XCTAssertEqual(failure.fallbackNote, "Raw transcript pasted instead")
    }

    // MARK: - Config migration

    func testExistingConfigIsOfferedSmoothOnce() throws {
        let old = Data(#"{"schema_version":1,"modes":[{"name":"raw","kind":"raw"},{"name":"prompt","kind":"llm","prompt":"p"}]}"#.utf8)
        let config = try VoxJSON.decoder().decode(VoxConfig.self, from: old)
        XCTAssertNotNil(config.mode(named: "smooth"))
        XCTAssertNil(config.mode(named: "email"), "a built-in the user deleted earlier stays deleted")

        var removed = config
        try removed.removeMode(named: "smooth")
        let reloaded = try VoxJSON.decoder().decode(VoxConfig.self, from: try VoxJSON.encoder(pretty: false).encode(removed))
        XCTAssertNil(reloaded.mode(named: "smooth"), "deleting smooth sticks")
    }

    func testNewModeFieldsAreOptionalOnDecode() throws {
        let data = Data(#"{"name":"x","kind":"llm","prompt":"p"}"#.utf8)
        let mode = try VoxJSON.decoder().decode(ModeDefinition.self, from: data)
        XCTAssertNil(mode.examples)
        XCTAssertEqual(mode.effectiveOutputGuard, .default)
    }

    // MARK: - Speed levers

    func testOutputTokenCapScalesWithInputAndIsOffByDefault() {
        var llm = LLMConfig.default
        XCTAssertNil(llm.outputTokenLimit(forInputWords: 170), "no cap unless asked for")
        llm.outputTokenFactor = 1.5
        XCTAssertEqual(llm.outputTokenLimit(forInputWords: 100), 258)
        llm.maxOutputTokens = 64
        XCTAssertEqual(llm.outputTokenLimit(forInputWords: 100), 64, "an explicit cap wins")
    }

    func testThinkingOffAndCapReachTheRequestBody() async throws {
        let client = StubClient()
        client.response = Fixture.smoothed
        var llm = LLMConfig.default
        llm.disableThinking = true
        llm.outputTokenFactor = 2
        _ = try await ModeRunner(llmConfig: llm, clientFactory: { _ in client }).run(transcript: Fixture.raw, mode: .smooth)
        let request = try XCTUnwrap(client.lastRequest)
        XCTAssertTrue(request.disableThinking)
        XCTAssertNotNil(request.maxOutputTokens)
        let body = try JSONSerialization.jsonObject(with: try LiteLLMClient.body(for: request)) as? [String: Any]
        XCTAssertEqual(body?["reasoning_effort"] as? String, "none")
    }

    func testOllamaNativeRootAndLifecycleBody() {
        XCTAssertEqual(OllamaControl.nativeRoot(for: "http://127.0.0.1:11434/v1")?.absoluteString, "http://127.0.0.1:11434")
        XCTAssertEqual(OllamaControl.nativeRoot(for: "http://127.0.0.1:11434/v1/")?.absoluteString, "http://127.0.0.1:11434")
        XCTAssertEqual(OllamaControl.lifecycleBody(model: "m", keepAlive: "0")["keep_alive"] as? Int, 0)
        XCTAssertEqual(OllamaControl.lifecycleBody(model: "m", keepAlive: "30m")["keep_alive"] as? String, "30m")
        XCTAssertNil(OllamaControl.lifecycleBody(model: "m", keepAlive: nil)["keep_alive"])
    }

    func testWarmUpIsNeverSentToARemoteEndpoint() async {
        let remote = LLMConfig(baseURL: "https://api.example.com/v1")
        XCTAssertFalse(remote.isLoopbackEndpoint)
        let result = await OllamaControl.preload(config: remote)
        XCTAssertNil(result)
    }

    // MARK: - Eval helpers

    func testPercentileAndSummary() {
        XCTAssertEqual(ModeEval.percentile([5, 1, 3, 2, 4], 50), 3)
        XCTAssertEqual(ModeEval.percentile(Array(1...100), 95), 95)
        XCTAssertEqual(ModeEval.percentile([], 50), 0)
        let summary = ModeEval.summarize(model: "m", candidates: [
            .init(model: "m", output: "a", error: nil, latencyMs: 1000, wordRatio: 0.8, check: "ok"),
            .init(model: "m", output: "b", error: nil, latencyMs: 3000, wordRatio: 1.4, check: "too long"),
            .init(model: "m", output: nil, error: "timeout", latencyMs: 9000, wordRatio: nil, check: "error"),
        ])
        XCTAssertEqual(summary.errors, 1)
        XCTAssertEqual(summary.flagged, 2)
        XCTAssertEqual(summary.p95LatencyMs, 3000, "errors don't count toward latency")
    }

    func testReportHTMLEscapesTranscripts() {
        let report = ModeEval.Report(mode: "smooth", prompt: "p", endpoint: "http://127.0.0.1:11434/v1", generatedAt: Date(), rows: [
            .init(entryID: UUID(), createdAt: Date(), audioDurationMs: 46000, raw: "<script>x</script>", current: "c",
                  currentMode: "prompt", candidates: [.init(model: "m", output: "o", error: nil, latencyMs: 1, wordRatio: 1, check: "ok")]),
        ])
        let html = ModeEval.html(report)
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertTrue(html.contains("&lt;script&gt;"))
    }

    private func awaitResult(_ body: @escaping () async throws -> ModeResult) throws {
        let expectation = expectation(description: "run")
        var thrown: Error?
        Task {
            do { _ = try await body() } catch { thrown = error }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        if let thrown { throw thrown }
    }
}
