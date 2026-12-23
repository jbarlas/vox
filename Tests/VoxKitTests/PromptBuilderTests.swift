import XCTest

@testable import VoxKit

/// The one `initial_prompt` builder, shared by dictation and
/// re-transcription. Synthetic terms, throwaway VOX_HOME.
final class PromptBuilderTests: XCTestCase {
    private var home: URL!
    private var paths: VoxPaths!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vox-prompt-\(UUID().uuidString)")
        paths = VoxPaths(environment: ["VOX_HOME": home.path])
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func user(_ term: String) -> VocabularyEntry { VocabularyEntry(term: term, source: .user, weight: 1) }
    private func seeded(_ term: String) -> VocabularyEntry { VocabularyEntry(term: term, source: .corpus, weight: 0.5, score: 1) }

    func testWithoutRulesItIsExactlyTheExistingPrompt() {
        let entries = [user("Tidewater"), user("Priya"), seeded("Zephyrine"), seeded("Lightswitch")]
        let prompt = PromptBuilder.build(entries: entries)
        XCTAssertEqual(prompt.text, VocabInjector.initialPrompt(entries: entries))
        XCTAssertEqual(prompt.text, "Glossary: Tidewater, Priya, Zephyrine, Lightswitch.")
        XCTAssertEqual(prompt.includedTerms, ["Tidewater", "Priya", "Zephyrine", "Lightswitch"])
        XCTAssertEqual(prompt.offeredTerms, 4)
        XCTAssertFalse(prompt.isTruncated)
    }

    func testNoTermsMeansNoPrompt() {
        XCTAssertEqual(PromptBuilder.build(hand: []), .none)
        XCTAssertNil(PromptBuilder.build(hand: ["  "], ruleTerms: [""], corpus: []).text)
    }

    func testOrderIsHandThenRulesThenCorpus() {
        let prompt = PromptBuilder.build(hand: ["Priya"], ruleTerms: ["kubectl", "priya"], corpus: ["Kubectl", "Zephyrine"])
        XCTAssertEqual(prompt.includedTerms, ["Priya", "kubectl", "Zephyrine"], "de-duplicated case-insensitively, first wins")
    }

    func testRuleTermsHaveTheirOwnCap() {
        let rules = (0..<40).map { "Ruleterm\($0)" }
        let prompt = PromptBuilder.build(hand: ["Priya"], ruleTerms: rules, corpus: ["Zephyrine"])
        let ruleTerms = prompt.includedTerms.filter { $0.hasPrefix("Ruleterm") }
        XCTAssertFalse(ruleTerms.isEmpty)
        XCTAssertLessThanOrEqual(ruleTerms.joined(separator: ", ").count, PromptBuilder.maxRuleCharacters)
        XCTAssertEqual(prompt.includedTerms.first, "Priya")
        XCTAssertEqual(prompt.includedTerms.last, "Zephyrine", "corpus terms still follow the capped rules")
    }

    func testTruncationReportsWhichTermsMadeIt() {
        let corpus = (0..<300).map { "Corpusterm\($0)" }
        let prompt = PromptBuilder.build(hand: ["Priya"], corpus: corpus)
        let text = try! XCTUnwrap(prompt.text)
        XCTAssertLessThanOrEqual(text.count, VocabInjector.maxPromptCharacters)
        XCTAssertTrue(prompt.isTruncated)
        XCTAssertEqual(prompt.offeredTerms, 301)
        XCTAssertEqual(text, "Glossary: " + prompt.includedTerms.joined(separator: ", ") + ".")
        XCTAssertEqual(prompt.includedTerms.first, "Priya", "hand terms survive truncation")
    }

    /// TECH-DESIGN §8 (PR W): the pipeline's prompt and `Retranscriber`'s
    /// prompt are equal for the same config. Both go through
    /// `PromptBuilder.vocabulary(config:paths:)` and `build(entries:)`; the
    /// re-transcriber now includes corpus terms (it used hand terms only).
    func testDictationAndRetranscriptionPromptsAreEqualForTheSameConfig() throws {
        let corpus = CorpusVocabulary(sources: [], terms: [
            CorpusTerm(term: "Zephyrine", score: 9, count: 14), CorpusTerm(term: "Lightswitch", score: 8, count: 41),
        ])
        try CorpusVocabularyStore(paths: paths).save(corpus)
        let config = VoxConfig(vocabulary: ["Tidewater"])

        // What DictationPipeline does: vocabulary once, then build.
        let pipeline = PromptBuilder.build(entries: PromptBuilder.vocabulary(config: config, paths: paths))
        // What Retranscriber's `.dictation` prompt does.
        let retranscriber = PromptBuilder.dictationPrompt(config: config, paths: paths)
        XCTAssertEqual(pipeline, retranscriber)
        XCTAssertEqual(retranscriber.text, "Glossary: Tidewater, Zephyrine, Lightswitch.")
    }

    func testIncludedCountHandlesAPromptCutMidTerm() {
        let long = String(repeating: "x", count: 2000)
        let prompt = PromptBuilder.build(hand: [long])
        XCTAssertNotNil(prompt.text)
        XCTAssertEqual(prompt.includedTerms, [], "a term cut in half isn't counted as included")
        XCTAssertTrue(prompt.isTruncated)
    }
}
