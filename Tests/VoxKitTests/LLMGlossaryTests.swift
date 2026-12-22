import XCTest

@testable import VoxKit

private final class CapturingClient: ChatCompletionClient, @unchecked Sendable {
    var lastRequest: ChatCompletionRequest?
    func complete(_ request: ChatCompletionRequest) async throws -> String {
        lastRequest = request
        return "ok"
    }
}

/// What vocabulary an LLM-mode request carries: seeded terms stay on this
/// Mac by default, and the glossary is small and relevant. Synthetic terms.
final class LLMGlossaryTests: XCTestCase {
    private func user(_ term: String) -> VocabularyEntry { VocabularyEntry(term: term, source: .user, weight: 1) }
    private func seeded(_ term: String, score: Double = 10) -> VocabularyEntry {
        VocabularyEntry(term: term, source: .corpus, weight: 0.5, score: score)
    }

    private let mode = ModeDefinition(name: "tidy", kind: .llm, prompt: "Tidy.")

    private func systemPrompt(baseURL: String, seededToRemote: Bool = false) async throws -> String {
        let client = CapturingClient()
        let runner = ModeRunner(llmConfig: LLMConfig(baseURL: baseURL), clientFactory: { _ in client })
        _ = try await runner.run(
            transcript: "ask zefirine about the light switch rollout", mode: mode,
            vocabulary: [user("Priya"), seeded("Zephyrine"), seeded("Lightswitch")],
            seededToRemote: seededToRemote
        )
        return try XCTUnwrap(client.lastRequest).systemPrompt
    }

    func testSeededTermsGoOnlyToALocalEndpoint() async throws {
        let local = try await systemPrompt(baseURL: "http://127.0.0.1:11434/v1")
        XCTAssertTrue(local.contains("Zephyrine"))
        XCTAssertTrue(local.contains("Lightswitch"))
        XCTAssertTrue(local.contains("Priya"))

        let remote = try await systemPrompt(baseURL: "https://api.example.com/v1")
        XCTAssertFalse(remote.contains("Zephyrine"), "seeded terms never leave the Mac by default")
        XCTAssertFalse(remote.contains("Lightswitch"))
        XCTAssertTrue(remote.contains("Priya"), "hand-added terms are still sent")

        let optedIn = try await systemPrompt(baseURL: "https://api.example.com/v1", seededToRemote: true)
        XCTAssertTrue(optedIn.contains("Zephyrine"))
    }

    func testOnlySeededTermsTheTranscriptSoundsLikeAreIncluded() {
        let vocabulary = [seeded("Zephyrine"), seeded("Lightswitch"), seeded("Kubernetes"), seeded("Grafana")]
        let terms = LLMGlossary.terms(for: "the light switch deploy on zefirine", vocabulary: vocabulary, includeSeeded: true)
        XCTAssertEqual(Set(terms), ["Lightswitch", "Zephyrine"])
        // Closer matches rank first.
        let ranked = LLMGlossary.terms(
            for: "the light switch deploy on zefiriney", vocabulary: [seeded("Zephyrine", score: 99), seeded("Lightswitch")], includeSeeded: true
        )
        XCTAssertEqual(ranked, ["Lightswitch", "Zephyrine"])
    }

    func testTermsAlreadySpelledRightAreLeftOut() {
        let terms = LLMGlossary.terms(for: "Ask Zephyrine about Grafana.", vocabulary: [seeded("Zephyrine"), seeded("Grafana")], includeSeeded: true)
        XCTAssertEqual(terms, [])
        // A case difference is still worth fixing.
        XCTAssertEqual(LLMGlossary.terms(for: "ask zephyrine", vocabulary: [seeded("Zephyrine")], includeSeeded: true), ["Zephyrine"])
    }

    func testShortCommonWordsDontMatchLooseSpellings() {
        // Three or four letters must match exactly (ignoring case/spacing).
        XCTAssertEqual(LLMGlossary.terms(for: "the apt and the cap", vocabulary: [seeded("app"), seeded("API")], includeSeeded: true), [])
    }

    func testGlossaryIsCapped() {
        let many = (0..<200).map { seeded("Termname\($0)") }
        let transcript = (0..<200).map { "termname\($0)" }.joined(separator: " ")
        let terms = LLMGlossary.terms(for: transcript, vocabulary: many, includeSeeded: true)
        XCTAssertLessThanOrEqual(terms.count, LLMGlossary.maxSeeded)
        let users = (0..<100).map { user("Handaddedterm\($0)") }
        let capped = LLMGlossary.terms(for: "", vocabulary: users + many, includeSeeded: true)
        XCTAssertLessThanOrEqual(capped.joined(separator: ", ").count, LLMGlossary.maxCharacters)
        XCTAssertTrue(capped.allSatisfy { $0.hasPrefix("Handaddedterm") }, "user terms come first")
    }

    func testNoGlossaryWhenNothingApplies() async throws {
        let client = CapturingClient()
        let runner = ModeRunner(llmConfig: LLMConfig(baseURL: "http://127.0.0.1:11434/v1"), clientFactory: { _ in client })
        _ = try await runner.run(transcript: "nothing special here", mode: mode, vocabulary: [seeded("Zephyrine")])
        XCTAssertEqual(client.lastRequest?.systemPrompt, "Tidy.")
    }

    func testOptInDefaultsOffAndRoundTripsThroughConfigKeys() throws {
        var config = VoxConfig()
        XCTAssertFalse(config.sendsSeededVocabToRemoteLLM)
        try ConfigKeys.set("vocab.send_seeded_to_remote_llm", to: "true", in: &config)
        XCTAssertTrue(config.sendsSeededVocabToRemoteLLM)
        XCTAssertEqual(try ConfigKeys.get("vocab.send_seeded_to_remote_llm", from: config), "true")

        // And it survives the trip through config.json.
        let data = try VoxJSON.encoder().encode(config)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"send_seeded_vocab_to_remote_llm\":true"))
        let decoded = try VoxJSON.decoder().decode(VoxConfig.self, from: data)
        XCTAssertTrue(decoded.sendsSeededVocabToRemoteLLM)
    }
}
