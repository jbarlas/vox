import XCTest

@testable import VoxKit

/// A failed LLM mode delivers the local `cleanup` of the transcript, never
/// the raw transcript unless cleanup itself can't produce text. Every client
/// here is a fake: no test reaches an LLM endpoint.
private final class FakeClient: ChatCompletionClient, @unchecked Sendable {
    var response = "Check the deploy logs."
    var error: Error?
    private(set) var calls = 0

    func complete(_ request: ChatCompletionRequest) async throws -> String {
        calls += 1
        if let error { throw error }
        return response
    }
}

private struct CleanupBroke: Error {}

final class ModeFallbackTests: XCTestCase {
    private let spoken = "um so check the the deploy logs"

    private func runner(_ client: FakeClient) -> ModeRunner {
        ModeRunner(llmConfig: .default, clientFactory: { _ in client })
    }

    // MARK: - The fallback text

    func testFallbackIsTheLocalCleanup() {
        let degraded = ModeRunner.fallback(for: spoken)
        XCTAssertEqual(degraded.fallback, .cleanup)
        XCTAssertEqual(degraded.text, TextCleanup.clean(spoken))
        XCTAssertNotEqual(degraded.text, spoken, "fillers and the stutter are gone")
    }

    func testCleanupThatThrowsFallsBackToRaw() {
        let degraded = ModeRunner.fallback(for: spoken, cleanup: { _ in throw CleanupBroke() })
        XCTAssertEqual(degraded.fallback, .raw)
        XCTAssertEqual(degraded.text, spoken)
    }

    func testCleanupThatEmptiesRealWordsFallsBackToRaw() {
        let degraded = ModeRunner.fallback(for: spoken, cleanup: { _ in "  " })
        XCTAssertEqual(degraded.fallback, .raw)
        XCTAssertEqual(degraded.text, spoken)
    }

    func testBlankTranscriptStaysBlank() {
        let degraded = ModeRunner.fallback(for: "   ")
        XCTAssertEqual(degraded.text.trimmingCharacters(in: .whitespaces), "")
    }

    // MARK: - runOrFallBack, for every way an LLM mode fails

    private func assertFallsBackToCleanup(
        _ client: FakeClient, mode: ModeDefinition = .smooth, file: StaticString = #filePath, line: UInt = #line
    ) async -> ModeRunner.Outcome {
        let outcome = await runner(client).runOrFallBack(transcript: spoken, mode: mode)
        XCTAssertEqual(outcome.fallback, .cleanup, file: file, line: line)
        XCTAssertEqual(outcome.result.text, TextCleanup.clean(spoken), file: file, line: line)
        XCTAssertEqual(outcome.result.mode, mode.name, "history keeps the mode that was asked for", file: file, line: line)
        XCTAssertEqual(outcome.error?.code, .llm, file: file, line: line)
        XCTAssertNil(outcome.result.llmModel, "no LLM output was used", file: file, line: line)
        return outcome
    }

    func testTimeoutFallsBackToCleanup() async {
        let client = FakeClient()
        client.error = VoxError.llm(LLMFailureMessage.timeout(endpoint: "http://127.0.0.1:9/v1/chat/completions", seconds: 60))
        _ = await assertFallsBackToCleanup(client)
    }

    func testHTTPErrorAndUnavailableModelFallBackToCleanup() async {
        let client = FakeClient()
        client.error = VoxError.llm(LLMFailureMessage.httpStatus(404))
        _ = await assertFallsBackToCleanup(client)
        client.error = VoxError.llm(LLMFailureMessage.unreachable(endpoint: "http://127.0.0.1:9"))
        _ = await assertFallsBackToCleanup(client)
    }

    func testAnErrorThatIsNotAVoxErrorIsWrappedAsAnLLMFailure() async {
        let client = FakeClient()
        client.error = URLError(.timedOut)
        let outcome = await assertFallsBackToCleanup(client)
        XCTAssertEqual(outcome.error?.message, "Mode 'smooth' failed")
    }

    func testRejectedOutputFallsBackToCleanup() async {
        let client = FakeClient()
        client.response = "Certainly! I can't open the deploy logs from here."
        let outcome = await assertFallsBackToCleanup(client)
        guard let error = outcome.error else { return XCTFail("the guard should have rejected the answer") }
        XCTAssertEqual(LLMFailureKind.classify(error), .rejectedOutput)
    }

    func testEmptyReplyFallsBackToCleanup() async {
        let client = FakeClient()
        client.response = "   "
        _ = await assertFallsBackToCleanup(client)
    }

    func testClientSetupFailureFallsBackToCleanup() async {
        let runner = ModeRunner(llmConfig: .default, clientFactory: { _ in
            throw VoxError.llm(LLMFailureMessage.emptyResponse)
        })
        let outcome = await runner.runOrFallBack(transcript: spoken, mode: .smooth)
        XCTAssertEqual(outcome.fallback, .cleanup)
        XCTAssertEqual(outcome.result.text, TextCleanup.clean(spoken))
    }

    func testFailureWithBrokenCleanupDeliversRaw() async {
        let client = FakeClient()
        client.error = URLError(.cannotConnectToHost)
        let outcome = await runner(client).runOrFallBack(
            transcript: spoken, mode: .smooth, cleanup: { _ in throw CleanupBroke() }
        )
        XCTAssertEqual(outcome.fallback, .raw)
        XCTAssertEqual(outcome.result.text, spoken)
        XCTAssertNotNil(outcome.error)
    }

    func testSuccessHasNoFallback() async {
        let client = FakeClient()
        client.response = "So check the deploy logs."
        let outcome = await runner(client).runOrFallBack(transcript: spoken, mode: .smooth)
        XCTAssertNil(outcome.error)
        XCTAssertNil(outcome.fallback)
        XCTAssertEqual(outcome.result.text, "So check the deploy logs.")
        XCTAssertEqual(client.calls, 1)
    }

    // MARK: - History and JSON keep that the mode failed and cleanup was used

    private func result(fallback: ModeFallback?, error: VoxError?) -> RecordResult {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return RecordResult(
            transcript: "So check the deploy logs.", rawTranscript: spoken, mode: "smooth", modeKind: .llm,
            model: "base.en", language: "en", durationMs: 1, audioDurationMs: 1, stopReason: .manual,
            startedAt: now, finishedAt: now, timings: RecordTimings(), modeError: error, fallback: fallback
        )
    }

    func testSessionEntryRecordsFailureAndCleanup() throws {
        let error = VoxError.llm(LLMFailureMessage.httpStatus(500))
        let entry = SessionEntry(result: result(fallback: .cleanup, error: error))
        XCTAssertEqual(entry.success, false)
        XCTAssertEqual(entry.errorCode, .llm)
        XCTAssertEqual(entry.fallback, .cleanup)
        XCTAssertEqual(entry.rawTranscript, spoken, "the original stays whisper's own text")

        let decoded = try JSONDecoder().decode(SessionEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded.fallback, .cleanup)
    }

    func testOldSessionEntryWithoutFallbackStillDecodes() throws {
        let old = #"{"id":"8D3C2E3B-8C61-4E4A-9E6B-2E0F3E1A9C11","transcript":"t","mode":"smooth","model":"base.en","createdAt":0,"success":false}"#
        let entry = try JSONDecoder().decode(SessionEntry.self, from: Data(old.utf8))
        XCTAssertNil(entry.fallback)
    }

    func testRecordJSONCarriesFallbackOnlyWhenTheModeFailed() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let failed = try XCTUnwrap(String(
            data: encoder.encode(result(fallback: .cleanup, error: VoxError.llm(LLMFailureMessage.emptyResponse))),
            encoding: .utf8
        ))
        XCTAssertTrue(failed.contains(#""fallback":"cleanup""#), failed)
        let clean = try XCTUnwrap(String(data: encoder.encode(result(fallback: nil, error: nil)), encoding: .utf8))
        XCTAssertFalse(clean.contains("fallback"), clean)
    }

    /// rev-vox-59-adv: an older Vox rewriting sessions.json drops `fallback`.
    /// A failed row whose text differs from the raw transcript was cleaned
    /// up, so it must not say the original was delivered.
    func testRowWrittenWithoutFallbackInfersItFromTheText() throws {
        func decode(transcript: String, raw: String?) throws -> InsightsSessionText? {
            var object: [String: Any] = [
                "id": "8D3C2E3B-8C61-4E4A-9E6B-2E0F3E1A9C11", "transcript": transcript, "mode": "smooth",
                "model": "base.en", "createdAt": 0, "success": false, "errorMessage": "Mode 'smooth' failed",
            ]
            if let raw { object["rawTranscript"] = raw }
            let entry = try JSONDecoder().decode(SessionEntry.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertNil(entry.fallback, "written without the field")
            return InsightsSessionText(entry: entry)
        }
        let cleaned = try decode(transcript: TextCleanup.clean(spoken), raw: spoken)
        XCTAssertEqual(cleaned?.fallback, .cleanup)
        XCTAssertEqual(cleaned?.modeFailureLabel, "mode failed · cleaned up without AI")
        XCTAssertEqual(cleaned?.modeFailureNote, "Mode 'smooth' failed. Vox cleaned up the transcript without AI instead.")

        // Pre-change rows delivered whisper's text as is.
        let raw = try decode(transcript: spoken, raw: "  \(spoken) ")
        XCTAssertEqual(raw?.fallback, .raw)
        XCTAssertEqual(raw?.modeFailureNote, "Mode 'smooth' failed. Vox delivered the original transcript instead.")
        let noRaw = try decode(transcript: spoken, raw: nil)
        XCTAssertNil(noRaw?.fallback, "no raw text to compare: don't guess")
        XCTAssertEqual(noRaw?.modeFailureLabel, "mode failed")
        XCTAssertEqual(noRaw?.modeFailureNote, "Mode 'smooth' failed.")
        XCTAssertNil(
            try decode(transcript: "Something else entirely.", raw: spoken)?.fallback,
            "text that is neither the raw transcript nor its cleanup: don't guess"
        )
    }

    /// rev-vox-59: a failed row whose raw transcript was later replaced by a
    /// re-transcription differs from it for that reason, not because it was
    /// cleaned up. Without a stored fallback, say only that the mode failed.
    func testRetranscribedRowWithoutFallbackGetsTheNeutralLabel() {
        var entry = SessionEntry(
            transcript: spoken, rawTranscript: "so check the deploy logs please", mode: "smooth", model: "base.en",
            success: false, errorCode: .llm, errorMessage: "Mode 'smooth' failed"
        )
        entry.retranscribedWith = "large-v3-turbo"
        entry.retranscribedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var text = InsightsSessionText(entry: entry)
        XCTAssertNil(text?.fallback)
        XCTAssertEqual(text?.modeFailureLabel, "mode failed")
        XCTAssertEqual(text?.modeFailureNote, "Mode 'smooth' failed.")

        // Even when the re-transcribed text happens to match: the marker wins.
        entry.rawTranscript = spoken
        XCTAssertNil(InsightsSessionText(entry: entry)?.fallback)

        // A stored fallback is still the answer after a re-transcription.
        entry.fallback = .cleanup
        entry.transcript = TextCleanup.clean(spoken)
        entry.rawTranscript = "so check the deploy logs please"
        text = InsightsSessionText(entry: entry)
        XCTAssertEqual(text?.fallback, .cleanup)
        XCTAssertEqual(text?.modeFailureLabel, "mode failed · cleaned up without AI")
    }

    // MARK: - Wording

    func testHUDSaysCleanedUpWithoutAI() {
        let error = VoxError.llm(LLMFailureMessage.timeout(endpoint: "http://127.0.0.1:9/v1/chat/completions", seconds: 60))
        func note(_ destination: OutputConfig.Destination, _ fallback: ModeFallback?) -> String? {
            guard case .failed(let failure) = HUDStateMachine.phase(for: Delivery(
                destination: destination, transcriptIsEmpty: false, mode: "smooth", usedLLM: true,
                modeError: error, fallback: fallback
            )) else { return nil }
            return failure.fallbackNote
        }
        XCTAssertEqual(note(.autoPaste, .cleanup), "Cleaned up without AI and pasted")
        XCTAssertEqual(note(.clipboard, .cleanup), "Cleaned up without AI and copied")
        XCTAssertEqual(note(.none, .cleanup), "Cleaned up without AI instead")
        XCTAssertEqual(note(.autoPaste, .raw), "Raw transcript pasted instead")
        XCTAssertEqual(note(.autoPaste, nil), "Raw transcript pasted instead")
    }

    /// A pinned terminal send (#76) says what the terminal got.
    func testHUDSaysWhatAPinnedTerminalGot() {
        let error = VoxError.llm(LLMFailureMessage.timeout(endpoint: "http://127.0.0.1:9/v1/chat/completions", seconds: 60))
        func note(_ fallback: ModeFallback?) -> String? {
            guard case .failed(let failure) = HUDStateMachine.phase(for: Delivery(
                destination: .none, transcriptIsEmpty: false, mode: "smooth", usedLLM: true,
                modeError: error, fallback: fallback, sentTo: "vox · claude"
            )) else { return nil }
            return failure.fallbackNote
        }
        XCTAssertEqual(note(.cleanup), "Cleaned up without AI and sent")
        XCTAssertEqual(note(.raw), "Raw transcript sent instead")
    }

    func testRecentSessionsSaysCleanedUpWithoutAI() {
        var entry = SessionEntry(
            transcript: TextCleanup.clean(spoken), rawTranscript: spoken, mode: "smooth", model: "base.en",
            success: false, errorCode: .llm, errorMessage: "Mode 'smooth' failed"
        )
        entry.fallback = .cleanup
        let text = InsightsSessionText(entry: entry)
        XCTAssertEqual(text?.modeFailureLabel, "mode failed · cleaned up without AI")
        XCTAssertEqual(text?.modeFailureNote, "Mode 'smooth' failed. Vox cleaned up the transcript without AI instead.")
        XCTAssertEqual(text?.showsSwitch, true, "the cleaned text differs, so the original is one tab away")

        entry.fallback = .raw
        entry.transcript = spoken
        let raw = InsightsSessionText(entry: entry)
        XCTAssertEqual(raw?.modeFailureLabel, "mode failed")
        XCTAssertEqual(raw?.modeFailureNote, "Mode 'smooth' failed. Vox delivered the original transcript instead.")

        entry.success = true
        entry.fallback = .cleanup
        XCTAssertNil(InsightsSessionText(entry: entry)?.modeFailureLabel, "no marker when the mode ran")
    }
}
