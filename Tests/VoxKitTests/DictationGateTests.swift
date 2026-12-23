import XCTest

@testable import VoxKit

/// Accidental and empty dictations skip transcription or the LLM. Every LLM
/// client here is a fake that counts calls: no test reaches an endpoint.
private final class CountingClient: ChatCompletionClient, @unchecked Sendable {
    private(set) var calls = 0
    var response = "Refined."

    func complete(_ request: ChatCompletionRequest) async throws -> String {
        calls += 1
        return response
    }
}

final class DictationGateTests: XCTestCase {
    private func runner(_ client: CountingClient, llm: LLMConfig = .default) -> ModeRunner {
        ModeRunner(llmConfig: llm, clientFactory: { _ in client })
    }

    // MARK: - (a) too short to transcribe

    func testRecordingUnderTheMinimumIsTooShort() {
        // Session 24CD355E: 256 ms of audio, whisper returned ".".
        XCTAssertTrue(DictationGate.isTooShort(audioDurationMs: 256, minimumSeconds: 0.4))
        XCTAssertTrue(DictationGate.isTooShort(audioDurationMs: 399, minimumSeconds: 0.4))
        XCTAssertFalse(DictationGate.isTooShort(audioDurationMs: 400, minimumSeconds: 0.4))
        XCTAssertFalse(DictationGate.isTooShort(audioDurationMs: 2_000, minimumSeconds: 0.4))
        XCTAssertFalse(DictationGate.isTooShort(audioDurationMs: 10, minimumSeconds: 0), "0 turns it off")
    }

    /// rev-vox-63/59-adv: a brisk "no" is ~280 ms voiced. Short with speech
    /// energy is transcribed; only short and silent is discarded.
    func testShortClipWithSpeechEnergyIsNotAccidental() {
        func tone(ms: Int, amplitude: Float) -> [Float] {
            (0..<(ms * 16)).map { amplitude * sin(Float($0) * 2 * .pi * 220 / 16_000) }
        }
        let quickNo = tone(ms: 290, amplitude: 0.1)  // about -23 dBFS
        let misclick = tone(ms: 256, amplitude: 0.001)  // about -63 dBFS
        let quiet = DictationGate.peakLevelDB(of: misclick)
        let loud = DictationGate.peakLevelDB(of: quickNo)
        XCTAssertLessThan(quiet, -45)
        XCTAssertGreaterThan(loud, -45)
        XCTAssertEqual(DictationGate.peakLevelDB(of: []), -160)
        XCTAssertEqual(DictationGate.peakLevelDB(of: [0, 0, 0]), -160)

        func accidental(_ ms: Int, _ level: Double, min: Double = 0.4) -> Bool {
            DictationGate.isAccidental(audioDurationMs: ms, peakLevelDB: level, minimumSeconds: min, silenceThresholdDB: -45)
        }
        XCTAssertTrue(accidental(256, quiet), "short and silent: a misclick")
        XCTAssertFalse(accidental(290, loud), "a quick 'no' is transcribed")
        XCTAssertFalse(accidental(2_000, quiet), "long enough: transcribed even if quiet")
        XCTAssertFalse(accidental(100, quiet, min: 0), "0 turns it off")
    }

    func testAMisclickIsNotASessionButOtherSkipsAre() {
        XCTAssertFalse(DictationGate.recordsSession(result(.tooShort)), "no history entry, no Insights row")
        XCTAssertTrue(DictationGate.recordsSession(result(.noSpeech)))
        XCTAssertTrue(DictationGate.recordsSession(result(.tooFewWords, transcript: "Yes.")))
        XCTAssertTrue(DictationGate.recordsSession(result(nil, transcript: "Hello there.")))
    }

    func testEmptyResultNeverReachesTheClipboardOrPaste() {
        XCTAssertFalse(DictationGate.delivers("", to: .clipboard))
        XCTAssertFalse(DictationGate.delivers(" \n", to: .autoPaste))
        XCTAssertTrue(DictationGate.delivers("Yes.", to: .autoPaste))
        XCTAssertTrue(DictationGate.delivers("", to: .json), "JSON still prints, with skip_reason")
        XCTAssertTrue(DictationGate.delivers("", to: .stdout))
    }

    func testTooShortShowsASubtleNoticeAndNothingDelivers() {
        let phase = HUDStateMachine.phase(for: Delivery(
            destination: .autoPaste, transcriptIsEmpty: true, mode: "smooth", usedLLM: false, skipReason: .tooShort
        ))
        XCTAssertEqual(phase, .succeeded(HUDOutcome(style: .notice, title: "Too short")))
        XCTAssertFalse(DictationGate.delivers(""))
        XCTAssertFalse(DictationGate.delivers("  \n"))
        XCTAssertTrue(DictationGate.delivers("Yes."))
    }

    // MARK: - (b) no letters or digits: nothing delivered, no LLM

    func testPunctuationOnlyIsNotSpeech() {
        for text in [".", "...", " . ", "—", "?!", "[BLANK_AUDIO]", "[BLANK_AUDIO] .", ""] {
            XCTAssertFalse(DictationGate.hasSpeech(text), text)
        }
        for text in ["a", "7", "Yes.", "好", "はい"] {
            XCTAssertTrue(DictationGate.hasSpeech(text), text)
        }
    }

    func testLoneFullStopIsNeverDeliveredInAnyMode() async throws {
        let client = CountingClient()
        for mode in [ModeDefinition.raw, .cleanup, .smooth, .instructionPrompt] {
            let result = try await runner(client).run(transcript: ".", mode: mode)
            XCTAssertEqual(result.text, "", mode.name)
            XCTAssertEqual(result.skipReason, .noSpeech, mode.name)
            XCTAssertNil(result.llmModel, mode.name)
        }
        XCTAssertEqual(client.calls, 0, "no LLM round trip for a full stop")
    }

    func testEmptyTranscriptIsNoSpeech() async throws {
        let client = CountingClient()
        let result = try await runner(client).run(transcript: "   ", mode: .smooth)
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.skipReason, .noSpeech)
        XCTAssertEqual(client.calls, 0)
    }

    // MARK: - (b) fewer than 2 words: skip the LLM, deliver the cleanup

    func testOneWordSkipsTheLLMAndDeliversTheCleanup() async throws {
        let client = CountingClient()
        let result = try await runner(client).run(transcript: "okay", mode: .smooth)
        XCTAssertEqual(client.calls, 0)
        XCTAssertEqual(result.text, TextCleanup.clean("okay"))
        XCTAssertEqual(result.skipReason, .tooFewWords)
        XCTAssertNil(result.llmModel, "no model ran")
        XCTAssertEqual(result.kind, .llm)
    }

    func testTwoWordsStillGoToTheLLM() async throws {
        let client = CountingClient()
        client.response = "Sounds good."
        let result = try await runner(client).run(transcript: "sounds good", mode: .smooth)
        XCTAssertEqual(client.calls, 1)
        XCTAssertNil(result.skipReason)
        XCTAssertEqual(result.text, "Sounds good.")
    }

    func testUnspacedScriptsCountCharactersNotTokens() {
        XCTAssertEqual(DictationGate.wordCount("okay"), 1)
        XCTAssertEqual(DictationGate.wordCount("um . okay"), 2)
        XCTAssertEqual(DictationGate.wordCount("[BLANK_AUDIO] hi"), 1, "noise annotations are not words")
        XCTAssertEqual(DictationGate.llmSkipReason(for: "hi [BLANK_AUDIO]", minimumWords: 2), .tooFewWords)
        XCTAssertEqual(DictationGate.llmSkipReason(for: "[BLANK_AUDIO]", minimumWords: 2), .noSpeech)
        XCTAssertGreaterThanOrEqual(DictationGate.wordCount("明日の会議は十時からです"), 2, "a whole sentence is not one word")
        XCTAssertNil(DictationGate.llmSkipReason(for: "明日の会議は十時からです", minimumWords: 2))
    }

    func testMinimumWordsIsConfigurable() async throws {
        let client = CountingClient()
        var llm = LLMConfig.default
        llm.minTranscriptWords = 4
        let short = try await runner(client, llm: llm).run(transcript: "check the logs", mode: .smooth)
        XCTAssertEqual(short.skipReason, .tooFewWords)
        XCTAssertEqual(client.calls, 0)

        llm.minTranscriptWords = 0
        _ = try await runner(client, llm: llm).run(transcript: "okay", mode: .smooth)
        XCTAssertEqual(client.calls, 1, "0 sends any transcript with a word in it")
    }

    func testRawAndCleanupModesAreUnchangedForRealWords() async throws {
        let client = CountingClient()
        let raw = try await runner(client).run(transcript: "okay", mode: .raw)
        XCTAssertEqual(raw.text, "okay")
        XCTAssertNil(raw.skipReason, "only LLM modes have a word threshold")
        let cleanup = try await runner(client).run(transcript: "um okay", mode: .cleanup)
        XCTAssertNil(cleanup.skipReason)
    }

    // MARK: - (c) config keys

    func testThresholdsHaveDefaultsAndConfigKeys() throws {
        var config = VoxConfig()
        XCTAssertEqual(try ConfigKeys.get("recording.min_duration_seconds", from: config), "0.4")
        XCTAssertEqual(try ConfigKeys.get("llm.min_transcript_words", from: config), "2")

        try ConfigKeys.set("recording.min_duration_seconds", to: "0.25", in: &config)
        try ConfigKeys.set("llm.min_transcript_words", to: "3", in: &config)
        XCTAssertEqual(config.recording.minimumDurationSeconds, 0.25)
        XCTAssertEqual(config.llm.minimumTranscriptWords, 3)

        try ConfigKeys.set("recording.min_duration_seconds", to: "off", in: &config)
        XCTAssertEqual(config.recording.minimumDurationSeconds, DictationGate.defaultMinimumDurationSeconds, "unset → default")
        try ConfigKeys.set("recording.min_duration_seconds", to: "0", in: &config)
        XCTAssertEqual(config.recording.minimumDurationSeconds, 0, "0 turns it off")

        XCTAssertThrowsError(try ConfigKeys.set("recording.min_duration_seconds", to: "-1", in: &config))
        XCTAssertThrowsError(try ConfigKeys.set("recording.min_duration_seconds", to: "9", in: &config))
        XCTAssertThrowsError(try ConfigKeys.set("llm.min_transcript_words", to: "-2", in: &config))
        XCTAssertTrue(ConfigKeys.all.contains("recording.min_duration_seconds"))
        XCTAssertTrue(ConfigKeys.all.contains("llm.min_transcript_words"))
    }

    func testOldConfigWithoutTheFieldsStillDecodes() throws {
        let data = try JSONEncoder.voxTestEncoder.encode(VoxConfig())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var recording = try XCTUnwrap(object["recording"] as? [String: Any])
        var llm = try XCTUnwrap(object["llm"] as? [String: Any])
        recording["min_duration_seconds"] = nil
        llm["min_transcript_words"] = nil
        object["recording"] = recording
        object["llm"] = llm
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let config = try decoder.decode(VoxConfig.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(config.recording.minDurationSeconds)
        XCTAssertEqual(config.recording.minimumDurationSeconds, 0.4)
        XCTAssertEqual(config.llm.minimumTranscriptWords, 2)
    }

    // MARK: - (d) the skip reason is recorded

    private func result(_ reason: DictationSkipReason?, transcript: String = "") -> RecordResult {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return RecordResult(
            transcript: transcript, rawTranscript: transcript.isEmpty ? "." : transcript, mode: "smooth", modeKind: .llm,
            model: "base.en", language: nil, durationMs: 300, audioDurationMs: 256, stopReason: .manual,
            startedAt: now, finishedAt: now, timings: RecordTimings(), skipReason: reason
        )
    }

    func testHistoryRecordsTheSkipReason() throws {
        for reason in [DictationSkipReason.tooShort, .noSpeech, .tooFewWords] {
            let entry = SessionEntry(result: result(reason))
            XCTAssertEqual(entry.skipReason, reason)
            XCTAssertEqual(entry.success, true, "a skip is not a failure")
            let decoded = try JSONDecoder().decode(SessionEntry.self, from: JSONEncoder().encode(entry))
            XCTAssertEqual(decoded.skipReason, reason)
        }
        XCTAssertNil(SessionEntry(result: result(nil, transcript: "Hello there.")).skipReason)
    }

    func testRecordJSONCarriesTheSkipReasonOnlyWhenSet() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let skipped = try XCTUnwrap(String(data: encoder.encode(result(.tooShort)), encoding: .utf8))
        XCTAssertTrue(skipped.contains(#""skip_reason":"tooShort""#), skipped)
        let ran = try XCTUnwrap(String(data: encoder.encode(result(nil, transcript: "Hi there.")), encoding: .utf8))
        XCTAssertFalse(ran.contains("skip_reason"), ran)
    }
}

private extension JSONEncoder {
    static var voxTestEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}
