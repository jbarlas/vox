import XCTest

@testable import VoxKit

/// Meeting notes with a fake LLM client. All text is synthetic.
final class MeetingNotesTests: XCTestCase {
    final class FakeClient: ChatCompletionClient, @unchecked Sendable {
        var requests: [ChatCompletionRequest] = []
        var reply: (ChatCompletionRequest) throws -> String
        init(reply: @escaping (ChatCompletionRequest) throws -> String) { self.reply = reply }
        func complete(_ request: ChatCompletionRequest) async throws -> String {
            requests.append(request)
            return try reply(request)
        }
    }

    private func transcript(lines: Int, wordsPerLine: Int = 10) -> SpeakerTranscript {
        SpeakerTranscript(
            durationMs: lines * 1000, engine: .init(model: "m", diarizer: "fake"),
            speakers: [.init(id: "S1", name: "Alex"), .init(id: "S2")],
            segments: (0..<lines).map {
                .init(speaker: $0 % 2 == 0 ? "S1" : "S2", startMs: $0 * 1000, endMs: $0 * 1000 + 900,
                      text: Array(repeating: "word", count: wordsPerLine).joined(separator: " "))
            }
        )
    }

    private func localConfig() -> VoxConfig {
        var config = VoxConfig()
        config.llm.baseURL = "http://127.0.0.1:11434/v1"
        config.llm.model = "local-model"
        return config
    }

    func testAShortMeetingIsOneRequestWithLabeledLinesInTranscriptTags() async throws {
        let client = FakeClient { _ in "Summary:\n- Talked.\nAction items:\n- None" }
        let writer = MeetingNotesWriter(config: localConfig(), clientFactory: { _ in client })
        let notes = try await writer.write(transcript(lines: 3), now: Date(timeIntervalSince1970: 5))
        XCTAssertEqual(client.requests.count, 1)
        let user = client.requests[0].userText
        XCTAssertTrue(user.hasPrefix("<transcript>"))
        XCTAssertTrue(user.contains("[0:00] Alex: word"))
        XCTAssertTrue(user.contains("[0:01] Speaker 2: word"))
        XCTAssertEqual(client.requests[0].systemPrompt, MeetingNotesWriter.builtIn.prompt)
        XCTAssertEqual(notes, MeetingNotes(
            text: "Summary:\n- Talked.\nAction items:\n- None", mode: "meeting-notes", llmModel: "local-model",
            createdAt: Date(timeIntervalSince1970: 5), speakerLabels: ["S1": "Alex", "S2": "Speaker 2"]
        ))
    }

    func testALongMeetingIsSummarizedInPartsThenMerged() async throws {
        let client = FakeClient { request in
            request.systemPrompt == MeetingNotesWriter.combine.prompt ? "merged" : "part notes"
        }
        let writer = MeetingNotesWriter(config: localConfig(), clientFactory: { _ in client })
        // 400 lines of ~13 words (with the label): several parts.
        let long = transcript(lines: 400)
        let parts = MeetingNotesWriter.parts(long)
        XCTAssertGreaterThan(parts.count, 2)
        XCTAssertEqual(parts.joined(separator: "\n").components(separatedBy: "\n").count, 400, "no line lost or split")
        final class Log: @unchecked Sendable { var values: [Double] = [] }
        let log = Log()
        let notes = try await writer.write(long) { log.values.append($0) }
        XCTAssertEqual(client.requests.count, parts.count + 1)
        XCTAssertTrue(client.requests.last!.userText.contains("Part 1:\npart notes"))
        XCTAssertEqual(notes.text, "merged")
        XCTAssertEqual(log.values, log.values.sorted())
        XCTAssertEqual(log.values.last, 1)
    }

    func testNotesNeverGoToARemoteEndpoint() async {
        var config = VoxConfig()
        config.llm.baseURL = "https://api.example.com/v1"
        let client = FakeClient { _ in "x" }
        let writer = MeetingNotesWriter(config: config, clientFactory: { _ in client })
        XCTAssertFalse(writer.isLocal)
        do {
            _ = try await writer.write(transcript(lines: 2))
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? VoxError)?.message, "Meeting notes only use an LLM on this Mac")
        }
        XCTAssertTrue(client.requests.isEmpty)
    }

    func testAUserModeNamedMeetingNotesReplacesThePromptAndIsNotADictationMode() async throws {
        var config = localConfig()
        config.modes.append(ModeDefinition(name: "meeting-notes", kind: .llm, prompt: "My own notes prompt."))
        let client = FakeClient { _ in "mine" }
        _ = try await MeetingNotesWriter(config: config, clientFactory: { _ in client }).write(transcript(lines: 1))
        XCTAssertEqual(client.requests.first?.systemPrompt, "My own notes prompt.")
        XCTAssertFalse(ModeDefinition.builtIns.contains { $0.name == MeetingNotesWriter.modeName })
    }

    func testAShortSummaryIsNotRejectedByTheEditGuard() async throws {
        // An edit mode's guard rejects output much shorter than its input;
        // a summary is meant to be.
        let client = FakeClient { _ in "Summary:\n- Short." }
        let notes = try await MeetingNotesWriter(config: localConfig(), clientFactory: { _ in client }).write(transcript(lines: 60))
        XCTAssertEqual(notes.text, "Summary:\n- Short.")
    }

    func testAnEmptyTranscriptHasNothingToSummarize() async {
        let empty = SpeakerTranscript(durationMs: 0, engine: .init(model: nil, diarizer: "none"), speakers: [], segments: [])
        do {
            _ = try await MeetingNotesWriter(config: localConfig(), clientFactory: { _ in FakeClient { _ in "x" } }).write(empty)
            XCTFail("expected an error")
        } catch {}
    }

    /// Records the endpoint of every request.
    final class Endpoints: @unchecked Sendable {
        var urls: [String] = []
    }

    func testEveryRequestOfALongMeetingGoesToTheLocalOverrideEvenWithACloudGlobalLLM() async throws {
        // Global LLM in the cloud; the user's meeting-notes mode points at
        // Ollama. The merge used to go to the global endpoint.
        var config = VoxConfig()
        config.llm.baseURL = "https://api.example.com/v1"
        config.llm.model = "cloud-model"
        config.modes.append(ModeDefinition(name: "Meeting-Notes", kind: .llm, prompt: "Local notes.", model: "phi4-mini", baseURL: "http://127.0.0.1:11434/v1"))
        let seen = Endpoints()
        let client = FakeClient { _ in "notes" }
        let writer = MeetingNotesWriter(config: config, clientFactory: { endpoint in
            seen.urls.append(endpoint.baseURL)
            return client
        })
        XCTAssertTrue(writer.isLocal)
        let long = transcript(lines: 400)
        XCTAssertGreaterThan(MeetingNotesWriter.parts(long).count, 1)
        let notes = try await writer.write(long)
        XCTAssertGreaterThan(seen.urls.count, MeetingNotesWriter.parts(long).count, "the parts and at least one merge")
        XCTAssertEqual(Set(seen.urls), ["http://127.0.0.1:11434/v1"])
        XCTAssertEqual(notes.llmModel, "phi4-mini")
        XCTAssertEqual(client.requests.first?.systemPrompt, "Local notes.", "the override is found whatever its case")
    }

    func testACloudOverrideIsRefusedBeforeAnyRequest() async {
        var config = localConfig()
        config.modes.append(ModeDefinition(name: "meeting-notes", kind: .llm, prompt: "x", baseURL: "https://api.example.com/v1"))
        let client = FakeClient { _ in "x" }
        let writer = MeetingNotesWriter(config: config, clientFactory: { _ in client })
        XCTAssertFalse(writer.isLocal)
        do {
            _ = try await writer.write(transcript(lines: 400))
            XCTFail("expected a refusal")
        } catch {}
        XCTAssertTrue(client.requests.isEmpty)
    }

    func testMergesAreBoundedAndHierarchical() async throws {
        // Each part's notes are long (~600 tokens), so no merge may hold
        // them all: merges come in rounds, every one within budget.
        let longNotes = Array(repeating: "- a point that was discussed at some length", count: 50).joined(separator: "\n")
        let client = FakeClient { request in
            request.systemPrompt == MeetingNotesWriter.combine.prompt ? longNotes : longNotes
        }
        let meeting = transcript(lines: 3000)
        let partCount = MeetingNotesWriter.parts(meeting).count
        XCTAssertGreaterThan(partCount, 8)
        _ = try await MeetingNotesWriter(config: localConfig(), clientFactory: { _ in client }).write(meeting)
        let merges = client.requests.filter { $0.systemPrompt == MeetingNotesWriter.combine.prompt }
        XCTAssertGreaterThan(merges.count, 1)
        for merge in merges {
            XCTAssertLessThanOrEqual(MeetingNotesWriter.estimatedTokens(merge.userText), MeetingNotesWriter.mergeTokens + 800)
        }
        XCTAssertEqual(client.requests.count, partCount + merges.count)
    }

    func testTextWithoutSpacesIsBudgetedByCharacters() {
        // 200 turns of 50 Japanese characters with no spaces: by words that
        // was a few words a turn, so one request held all 10,000 characters.
        let line = String(repeating: "会議の内容について話しました", count: 4).prefix(50)
        let meeting = SpeakerTranscript(
            durationMs: 200_000, engine: .init(model: "m", diarizer: "fake"), speakers: [.init(id: "S1")],
            segments: (0..<200).map { .init(speaker: "S1", startMs: $0 * 1000, endMs: $0 * 1000 + 900, text: String(line)) }
        )
        let parts = MeetingNotesWriter.parts(meeting)
        XCTAssertGreaterThanOrEqual(parts.count, 5)
        for part in parts { XCTAssertLessThanOrEqual(MeetingNotesWriter.estimatedTokens(part), MeetingNotesWriter.partTokens + 60) }
        // One huge turn is split, each piece keeping its time and speaker.
        let huge = SpeakerTranscript(
            durationMs: 1000, engine: .init(model: "m", diarizer: "fake"), speakers: [.init(id: "S1")],
            segments: [.init(speaker: "S1", startMs: 0, endMs: 1000, text: String(repeating: "話", count: 5000))]
        )
        let pieces = MeetingNotesWriter.parts(huge)
        XCTAssertGreaterThan(pieces.count, 2)
        XCTAssertTrue(pieces.allSatisfy { $0.hasPrefix("[0:00] Speaker 1: ") })
        XCTAssertEqual(pieces.map { $0.dropFirst("[0:00] Speaker 1: ".count) }.joined().count, 5000)
    }

    func testNotesKnowWhenASpeakerWasRenamedSince() async throws {
        let client = FakeClient { _ in "Summary:\n- x" }
        var meeting = transcript(lines: 2)
        let notes = try await MeetingNotesWriter(config: localConfig(), clientFactory: { _ in client }).write(meeting)
        XCTAssertFalse(notes.isStale(for: meeting))
        meeting.speakers[1].name = "Sam"
        XCTAssertTrue(notes.isStale(for: meeting))
        XCTAssertFalse(MeetingNotes(text: "old", mode: "m", llmModel: nil, createdAt: Date()).isStale(for: meeting), "older notes without labels")
    }

    /// #78's rule: loopback isn't enough. Each case is refused before any
    /// request is made.
    func testAProxyACloudModelAndALocalhostNameAreNotOnThisMac() async {
        var proxy = VoxConfig()                       // the default: LiteLLM on :4000
        proxy.llm.baseURL = "http://127.0.0.1:4000/v1"
        proxy.llm.model = "groq/llama-3.3-70b"
        var cloudModel = localConfig()                // Ollama, but a model it relays to ollama.com
        cloudModel.llm.model = "gpt-oss:120b-cloud"
        var cloudOverride = localConfig()             // a meeting-notes mode picking a cloud model
        cloudOverride.modes.append(ModeDefinition(name: "meeting-notes", kind: .llm, prompt: "x", model: "kimi-k2:cloud"))
        var named = localConfig()                     // a name, resolved at send time
        named.llm.baseURL = "http://ollama.localhost:11434/v1"
        for (name, config) in [("proxy", proxy), ("cloud model", cloudModel), ("cloud override", cloudOverride), ("*.localhost", named)] {
            let client = FakeClient { _ in "x" }
            let writer = MeetingNotesWriter(config: config, clientFactory: { _ in client })
            XCTAssertFalse(writer.isLocal, name)
            do {
                _ = try await writer.write(transcript(lines: 400))
                XCTFail("\(name): expected a refusal")
            } catch {
                XCTAssertEqual((error as? VoxError)?.message, "Meeting notes only use an LLM on this Mac", name)
            }
            XCTAssertTrue(client.requests.isEmpty, "\(name): nothing sent")
        }
        XCTAssertTrue(MeetingNotesWriter(config: proxy).notLocalError.detail?.contains("a local proxy that can forward off this Mac") ?? false)
    }

    func testAProxyTheUserVouchesForIsOnThisMac() async throws {
        var config = VoxConfig()
        config.llm.baseURL = "http://127.0.0.1:4000/v1"
        config.llm.model = "local-model"
        config.llm.onDeviceEndpoints = ["127.0.0.1:4000"]
        let client = FakeClient { _ in "Summary:\n- x" }
        let writer = MeetingNotesWriter(config: config, clientFactory: { _ in client })
        XCTAssertTrue(writer.isLocal)
        _ = try await writer.write(transcript(lines: 3))
        XCTAssertEqual(client.requests.count, 1)
    }
}
