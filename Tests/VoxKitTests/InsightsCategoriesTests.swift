import XCTest

@testable import VoxKit

final class InsightsCategoriesTests: XCTestCase {
    private let list = InsightsCategories.defaultList

    func testNormalizeKeepsOtherLastAndDropsDuplicates() {
        XCTAssertEqual(
            InsightsCategories.normalize([" Coding ", "other", "coding", "", "Garden"]),
            ["Coding", "Garden", "Other"]
        )
        XCTAssertEqual(InsightsCategories.normalize([]), ["Other"])
        let many = (1...20).map { "Cat \($0)" }
        XCTAssertEqual(InsightsCategories.normalize(many).count, InsightsCategories.maxCount)
        XCTAssertEqual(InsightsCategories.normalize(many).last, "Other")
    }

    func testMatchToleratesWhatSmallModelsWrite() {
        XCTAssertEqual(InsightsCategories.match("Coding & tools", in: list), "Coding & tools")
        XCTAssertEqual(InsightsCategories.match("coding and tools", in: list), "Coding & tools")
        XCTAssertEqual(InsightsCategories.match("Email/messages", in: list), "Email & messages")
        XCTAssertEqual(InsightsCategories.match("Research.", in: list), "Research")
        XCTAssertEqual(InsightsCategories.match("Coding", in: list), "Coding & tools")
        XCTAssertEqual(InsightsCategories.match("other", in: list), "Other")
        XCTAssertNil(InsightsCategories.match("Gardening", in: list))
        XCTAssertNil(InsightsCategories.match("", in: list))
    }

    /// The keyword fallback re-sorts sessions analysed before categories
    /// existed, from their stored topic and summary only.
    func testKeywordFallbackSortsTypicalTopics() {
        let cases: [(String, String, String)] = [
            ("swift build errors", "Asks why the Swift build fails after the rebase.", "Coding & tools"),
            ("git rebase", "Explains how to rebase the feature branch onto main.", "Coding & tools"),
            ("terminal command", "Dictates a command to tail the deploy logs.", "Coding & tools"),
            ("slack reply", "Tells a teammate the fix will ship tomorrow.", "Email & messages"),
            ("email to landlord", "Emails the landlord about the boiler service date.", "Email & messages"),
            ("weekly plan", "Lists three priorities for the coming week.", "Planning & tasks"),
            ("project readme", "Drafts the setup section of a project README.", "Docs & writing"),
            ("standup notes", "Notes what was done yesterday and what is blocked.", "Meetings & notes"),
            ("model comparison", "Compares two local models for speed and quality.", "Research"),
            ("rental listing", "Describes a flat for a rental listing.", "Property & business"),
            ("invoice follow-up", "Chases an unpaid invoice from last month.", "Property & business"),
            ("dinner plans", "Suggests a time and place for Friday dinner.", "Personal"),
            ("haiku", "A short poem about autumn leaves.", "Other"),
        ]
        for (topic, summary, expected) in cases {
            XCTAssertEqual(InsightsCategories.classify(topic: topic, summary: summary, in: list), expected, topic)
        }
    }

    func testCustomCategoriesMatchByTheirOwnWords() {
        let custom = InsightsCategories.normalize(["Gardening", "Coding & tools"])
        XCTAssertEqual(InsightsCategories.classify(topic: "garden beds", summary: "Plans spring gardening.", in: custom), "Gardening")
        XCTAssertEqual(InsightsCategories.classify(topic: "git rebase", summary: nil, in: custom), "Coding & tools")
    }

    func testEffectiveCategoryFallsBackWhenTheListChanges() {
        var record = AnalysisRecord(id: UUID(), status: .analyzed, topic: "slack reply", summary: "Replies to a teammate.")
        XCTAssertEqual(InsightsCategories.effective(record, in: list), "Email & messages", "no category yet: rules")
        record.category = "Research"
        record.categorySource = .llm
        XCTAssertEqual(InsightsCategories.effective(record, in: list), "Research", "stored category wins")
        let renamed = InsightsCategories.normalize(["Messages", "Investigation"])
        XCTAssertEqual(InsightsCategories.effective(record, in: renamed), "Messages", "removed category: rules over the new list")
        XCTAssertNil(InsightsCategories.effective(AnalysisRecord(id: UUID(), status: .failed), in: list))
    }

    func testPromptListsTheCategoriesAndParsesTheReply() {
        let system = InsightsPrompt.system(categories: ["Garden"])
        XCTAssertTrue(system.contains("Categories: Garden; Other"))
        XCTAssertTrue(system.contains("use \"Other\""))
        let parsed = InsightsPrompt.parse(#"Sure: {"category": "Coding and tools", "topic": "Git Rebase", "summary": "Rebases a branch."}"#)
        XCTAssertEqual(parsed?.category, "Coding and tools")
        XCTAssertEqual(parsed?.topic, "git rebase")
        XCTAssertEqual(InsightsPrompt.parseCategory(#"{"category":"Research"}"#), "Research")
        XCTAssertNil(InsightsPrompt.parse(#"{"category": "Research"}"#), "a topic is still required")
    }

    func testAggregatesCategoriesWithTheirTopicsAndAgreement() {
        let now = Date()
        let rows = (0..<4).map { InsightsRow(startedAt: now.addingTimeInterval(Double(-$0) * 60), words: 10) }
        var analyses: [UUID: AnalysisRecord] = [:]
        func add(_ index: Int, topic: String, summary: String, category: String?, source: AnalysisRecord.CategorySource? = .llm) {
            analyses[rows[index].id] = AnalysisRecord(
                id: rows[index].id, status: .analyzed, topic: topic, summary: summary,
                category: category, categorySource: category == nil ? nil : source
            )
        }
        add(0, topic: "git rebase", summary: "Rebases the branch.", category: "Coding & tools")
        add(1, topic: "swift build errors", summary: "Fixes the build.", category: "Coding & tools")
        add(2, topic: "dinner plans", summary: "Plans Friday dinner.", category: "Research")
        add(3, topic: "slack reply", summary: "Replies to a teammate.", category: nil)
        analyses[rows[0].id]?.categoryVerdict = true
        analyses[rows[0].id]?.categoryJudged = "Coding & tools"
        analyses[rows[2].id]?.categoryVerdict = false
        analyses[rows[2].id]?.categoryJudged = "Personal"  // judged before a move: no longer applies

        let categories = InsightsAggregator.topCategories(rows, analyses: analyses, categories: list)
        XCTAssertEqual(categories.first?.category, "Coding & tools")
        XCTAssertEqual(categories.first?.sessions, 2)
        XCTAssertEqual(Set(categories.first?.topics.map(\.topic) ?? []), ["git rebase", "swift build errors"])
        XCTAssertEqual(categories.map(\.category).sorted(), ["Coding & tools", "Email & messages", "Research"])

        let status = InsightsAggregator.analysisStatus(rows, analyses: analyses, categories: list)
        XCTAssertEqual(status.categoryMoved, 0, "old ✓/✗ marks are not moves")
        XCTAssertEqual(status.modelCategorized, 3)
        XCTAssertEqual(status.categoryCompared, 3)
        XCTAssertEqual(status.categoryAgreed, 2, "dinner plans: the LLM said Research, the rules say Personal")
        XCTAssertEqual(status.categoryFromRules, 1)

        let filtered = InsightsAggregator.recent(rows, analyses: analyses, categories: list, inCategory: "Coding & tools")
        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(InsightsAggregator.recent(rows, analyses: analyses, matching: "email", categories: list).count, 1)
    }

    /// rev-vox-43 on #48: substring matching put off-list replies in the
    /// wrong category.
    func testMatchUsesWholeWordsOnly() {
        let custom = ["Art", "Travel", "Email & messages", "AI", "Other"]
        XCTAssertNil(InsightsCategories.match("party planning", in: custom))
        XCTAssertNil(InsightsCategories.match("Startup", in: custom))
        XCTAssertNil(InsightsCategories.match("maintenance", in: custom))
        XCTAssertNil(InsightsCategories.match("personality test", in: list))
        XCTAssertEqual(InsightsCategories.match("AI", in: custom), "AI")
        XCTAssertEqual(InsightsCategories.match("category: email & messages", in: custom), "Email & messages")
        XCTAssertEqual(InsightsCategories.match("Personal", in: list), "Personal")
        XCTAssertEqual(InsightsCategories.match("Coding", in: list), "Coding & tools")
        XCTAssertEqual(InsightsCategories.match("Email/messages", in: list), "Email & messages")
    }

    /// Moving a session by hand is a ✗ on the model's category, and it keeps
    /// counting after the move; a mark on the user's own category never counts.
    func testMovedSessionCountsAsWrongCategory() {
        let row = InsightsRow(startedAt: Date(), words: 10)
        var record = AnalysisRecord(
            id: row.id, status: .analyzed, topic: "model comparison", summary: "Compares two models.",
            category: "Research", categorySource: .llm
        )
        // What InsightsModel.setCategory records for a move.
        record.categoryVerdict = false
        record.categoryJudged = "Research"
        record.category = "Coding & tools"
        record.categorySource = .user
        var status = InsightsAggregator.analysisStatus([row], analyses: [row.id: record], categories: list)
        XCTAssertEqual(status.categoryMoved, 1)
        XCTAssertEqual(status.modelCategorized, 1)
        XCTAssertEqual(status.categoryMissRate, 1)

        // Moved back to the LLM's category: the model was right after all.
        record.category = "Research"
        status = InsightsAggregator.analysisStatus([row], analyses: [row.id: record], categories: list)
        XCTAssertEqual(status.categoryMoved, 0)
        XCTAssertEqual(status.modelCategorized, 1)

        // An old ✓ on a category the user picked says nothing about the model.
        record.category = "Coding & tools"
        record.categoryVerdict = true
        record.categoryJudged = "Coding & tools"
        status = InsightsAggregator.analysisStatus([row], analyses: [row.id: record], categories: list)
        XCTAssertEqual(status.categoryMoved, 0)
        XCTAssertEqual(status.modelCategorized, 0)

        // Set by hand over the keyword fallback (no LLM category): not a miss.
        record.categoryVerdict = nil
        record.categoryJudged = nil
        status = InsightsAggregator.analysisStatus([row], analyses: [row.id: record], categories: list)
        XCTAssertEqual(status.categoryMoved, 0)
    }

    /// The pane's "N sessions sorted by keyword rules", the progress total
    /// and the re-categorise pass all use one selection: all time, apps
    /// still in Insights, not set by hand.
    func testRecategorizableMatchesWhatThePassSends() {
        let kept = InsightsRow(startedAt: Date(), words: 10, app: AppRef(bundleID: "com.example.kept", name: "Kept"))
        let excluded = InsightsRow(startedAt: Date(), words: 10, app: AppRef(bundleID: "com.example.secret", name: "Secret"))
        let byHand = InsightsRow(startedAt: Date(), words: 10)
        let listed = InsightsRow(startedAt: Date(), words: 10)
        var analyses: [UUID: AnalysisRecord] = [:]
        for row in [kept, excluded, byHand, listed] {
            analyses[row.id] = AnalysisRecord(id: row.id, status: .analyzed, topic: "notes", summary: "Notes.")
        }
        analyses[byHand.id]?.category = "Research"
        analyses[byHand.id]?.categorySource = .user
        analyses[listed.id]?.category = "Research"
        analyses[listed.id]?.categorySource = .llm
        var config = InsightsConfig.default
        config.excludedApps = [AppExclusion(bundleID: "com.example.secret", excludeFromInsights: true)]
        let ids = InsightsAggregator.recategorizable([kept, excluded, byHand, listed], analyses: analyses, config: config).map(\.id)
        XCTAssertEqual(ids, [kept.id])
    }

    func testConfigKeyEditsTheList() throws {
        var config = VoxConfig()
        XCTAssertEqual(config.insightsSettings.categoryList, list)
        try ConfigKeys.set("insights.categories", to: "Work, Home, other", in: &config)
        XCTAssertEqual(config.insightsSettings.categoryList, ["Work", "Home", "Other"])
        XCTAssertEqual(try ConfigKeys.get("insights.categories", from: config), "Work, Home, Other")
        try ConfigKeys.set("insights.categories", to: "default", in: &config)
        XCTAssertNil(config.insights?.categories)
    }
}

final class InsightsCategoryAnalyzerTests: XCTestCase {
    typealias FakeClient = InsightsAnalyzerTests.FakeClient
    typealias Box = InsightsAnalyzerTests.Box

    var directory: URL!
    var store: InsightsStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-categories-\(UUID().uuidString)")
        store = InsightsStore(paths: VoxPaths(supportDirectory: directory))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func analyzer(
        texts: [UUID: String] = [:],
        config: InsightsConfig = .default,
        reply: @escaping @Sendable (ChatCompletionRequest) async throws -> String
    ) -> InsightsAnalyzer {
        InsightsAnalyzer(
            store: store,
            llm: LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: "phi4-mini"),
            config: config,
            transcripts: { texts },
            clientFactory: { _ in FakeClient(reply: reply) }
        )
    }

    func testStoresTheListCategoryAndDropsOneOutsideIt() async throws {
        let first = InsightsRow(startedAt: Date(), words: 5)
        let second = InsightsRow(startedAt: Date().addingTimeInterval(-60), words: 5)
        try store.append(first)
        try store.append(second)
        let prompts = Box<[String]>([])
        _ = try await analyzer(texts: [first.id: "rebase the branch", second.id: "water the tomatoes"]) { request in
            prompts.value.append(request.systemPrompt)
            return request.userText.contains("rebase")
                ? #"{"category":"coding and tools","topic":"git rebase","summary":"Rebases a branch."}"#
                : #"{"category":"Gardening","topic":"tomatoes","summary":"Waters the tomatoes."}"#
        }.run()
        XCTAssertTrue(prompts.value.allSatisfy { $0.contains("Categories: Coding & tools;") && $0.contains("Other") })
        XCTAssertEqual(store.analyses()[first.id]?.category, "Coding & tools")
        XCTAssertEqual(store.analyses()[first.id]?.categorySource, .llm)
        XCTAssertNil(store.analyses()[second.id]?.category, "off the list: left to the keyword fallback")
    }

    /// Sessions analysed before categories existed are sorted from their
    /// stored topic and summary: the transcript is never sent, and a
    /// category set by hand is never touched.
    func testRecategorizeSendsOnlyTopicAndSummary() async throws {
        let old = InsightsRow(startedAt: Date(), words: 5)
        let manual = InsightsRow(startedAt: Date().addingTimeInterval(-60), words: 5)
        let done = InsightsRow(startedAt: Date().addingTimeInterval(-120), words: 5)
        for row in [old, manual, done] { try store.append(row) }
        try store.appendAnalysis(AnalysisRecord(id: old.id, status: .analyzed, topic: "landlord email", summary: "Emails the landlord."))
        try store.appendAnalysis(AnalysisRecord(
            id: manual.id, status: .analyzed, topic: "tomatoes", summary: "Waters plants.",
            category: "Personal", categorySource: .user
        ))
        try store.appendAnalysis(AnalysisRecord(
            id: done.id, status: .analyzed, topic: "git", summary: "Commits.", category: "Coding & tools", categorySource: .llm
        ))
        let sent = Box<[ChatCompletionRequest]>([])
        let outcome = try await analyzer(texts: [old.id: "SECRET TRANSCRIPT"]) { request in
            sent.value.append(request)
            return #"{"category": "Email & messages"}"#
        }.recategorize()
        XCTAssertEqual(outcome.analyzed, 1)
        XCTAssertEqual(sent.value.count, 1)
        XCTAssertEqual(sent.value.first?.userText, "<note>topic: landlord email. summary: Emails the landlord.</note>")
        XCTAssertFalse(sent.value.contains { $0.userText.contains("SECRET") })
        XCTAssertEqual(store.analyses()[old.id]?.category, "Email & messages")
        XCTAssertEqual(store.analyses()[old.id]?.categorySource, .llmFromSummary)
        XCTAssertEqual(store.analyses()[manual.id]?.category, "Personal")
    }

    func testReanalysisKeepsAHandSetCategory() async throws {
        let row = InsightsRow(startedAt: Date(), words: 5)
        try store.append(row)
        try store.appendAnalysis(AnalysisRecord(
            id: row.id, status: .analyzed, topic: "tomatoes", summary: "Waters plants.",
            category: "Personal", categorySource: .user
        ))
        _ = try await analyzer(texts: [row.id: "water the tomatoes"]) { _ in
            #"{"category":"Research","topic":"tomatoes","summary":"Waters plants."}"#
        }.run(ids: [row.id])
        XCTAssertEqual(store.analyses()[row.id]?.category, "Personal")
        XCTAssertEqual(store.analyses()[row.id]?.categorySource, .user)
    }
}
