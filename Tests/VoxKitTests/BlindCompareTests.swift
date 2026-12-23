import XCTest

@testable import VoxKit

// Synthetic data only; nothing is sent anywhere.
final class BlindCompareTests: XCTestCase {
    struct Fixed: RandomNumberGenerator {
        var value: UInt64
        mutating func next() -> UInt64 { value }
    }

    var directory: URL!
    var paths: VoxPaths!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-compare-\(UUID().uuidString)")
        paths = VoxPaths(supportDirectory: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func candidates() -> [ResolvedCandidate] {
        var config = VoxConfig()
        config.llm.baseURL = "http://127.0.0.1:9/v1"
        config.evaluation = EvaluationConfig(candidates: [EvalCandidate(mode: "smooth", model: "b:1b")])
        return EvalCandidates.resolve(config: config, prompts: [], modesWithIdeals: ["smooth"]).candidates
    }

    func goldCase(_ n: Int, revision: Int = 1) -> GoldCase {
        GoldCase(
            id: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))!, revision: revision,
            raw: "say thing \(n)", ideal: "Say thing \(n).", source: .marked, mode: "smooth"
        )
    }

    func output(_ candidate: ResolvedCandidate, _ goldCase: GoldCase, _ text: String) -> EvalOutput {
        EvalOutput(
            candidateKey: candidate.key, caseID: goldCase.id, caseRevision: goldCase.revision, output: text, error: nil,
            latencyMs: 1, score: nil, ranAt: Date()
        )
    }

    func testPairsOnlyDifferingCurrentOutputs() {
        let c = candidates()
        XCTAssertEqual(c.count, 2)
        let same = goldCase(1)
        let differs = goldCase(2)
        let outputs = [
            output(c[0], same, "Say thing 1."), output(c[1], same, "say thing 1"),  // identical after normalizing
            output(c[0], differs, "Say thing 2."), output(c[1], differs, "Say 2."),
        ]
        var random = Fixed(value: 0)
        let pair = ComparePairing.next(cases: [same, differs], outputs: outputs, candidates: c, picks: [], using: &random)
        XCTAssertEqual(pair?.goldCase.id, differs.id)
    }

    func testStaleOutputsAreNotShown() {
        let c = candidates()
        let revised = goldCase(1, revision: 2)
        let outputs = [output(c[0], goldCase(1), "A."), output(c[1], goldCase(1), "B.")]  // revision 1
        XCTAssertNil(ComparePairing.next(cases: [revised], outputs: outputs, candidates: c, picks: []))
    }

    func testJudgedAndSkippedPairsDontRepeatAndSidesShuffle() {
        let c = candidates()
        let one = goldCase(1)
        let outputs = [output(c[0], one, "A."), output(c[1], one, "B.")]
        var low = Fixed(value: 0)
        var high = Fixed(value: .max)
        let a = ComparePairing.next(cases: [one], outputs: outputs, candidates: c, picks: [], using: &low)!
        let b = ComparePairing.next(cases: [one], outputs: outputs, candidates: c, picks: [], using: &high)!
        XCTAssertNotEqual(a.left.candidateKey, b.left.candidateKey, "the generator decides the side")
        let pick = ComparePick(caseID: one.id, caseRevision: 1, leftKey: a.left.candidateKey, rightKey: a.right.candidateKey, verdict: .left)
        XCTAssertNil(ComparePairing.next(cases: [one], outputs: outputs, candidates: c, picks: [pick]))
        let skip = ComparePairing.judgedKey(one.id, 1, c[1].key, c[0].key)
        XCTAssertNil(ComparePairing.next(cases: [one], outputs: outputs, candidates: c, picks: [], skipping: [skip]))
        XCTAssertNotNil(ComparePairing.next(cases: [goldCase(1, revision: 2)], outputs: outputs.map {
            var o = $0; o.caseRevision = 2; return o
        }, candidates: c, picks: [pick]), "a revised ideal can be judged again")
    }

    func testBradleyTerryRanksTheWinnerAndIntervalsWidenWithFewPicks() {
        let id = UUID()
        let few = [ComparePick(caseID: id, caseRevision: 1, leftKey: "a", rightKey: "b", verdict: .left)]
        let many = (0..<40).map { i in
            ComparePick(caseID: id, caseRevision: 1, leftKey: "a", rightKey: "b", verdict: i % 4 == 0 ? .right : .left)
        }
        let fewStandings = CompareRanking.standings(few, keys: ["a", "b"])
        let manyStandings = CompareRanking.standings(many, keys: ["a", "b"])
        XCTAssertEqual(fewStandings.first?.key, "a")
        XCTAssertEqual(manyStandings.first?.key, "a")
        XCTAssertTrue(fewStandings[0].strength.isFinite, "a perfect record doesn't run to infinity")
        let fewWidth = fewStandings[0].high - fewStandings[0].low
        let manyWidth = manyStandings[0].high - manyStandings[0].low
        XCTAssertGreaterThan(fewWidth, manyWidth)
        XCTAssertEqual(manyStandings[0].wins, 30)
        XCTAssertEqual(manyStandings[0].losses, 10)
        XCTAssertEqual(manyStandings[0].winRate, 0.75, accuracy: 0.001)
    }

    func testTiesAndBothBadCountHalf() {
        let id = UUID()
        let picks = [
            ComparePick(caseID: id, caseRevision: 1, leftKey: "a", rightKey: "b", verdict: .tie),
            ComparePick(caseID: id, caseRevision: 1, leftKey: "b", rightKey: "a", verdict: .bothBad),
        ]
        let standings = CompareRanking.standings(picks, keys: ["a", "b"])
        XCTAssertEqual(standings[0].strength, standings[1].strength, accuracy: 0.001)
        XCTAssertEqual(standings[0].winRate, 0.5, accuracy: 0.001)
    }

    func testWilsonInterval() {
        let (low, high) = CompareRanking.wilson(successes: 8, trials: 10)
        XCTAssertEqual(low, 0.490, accuracy: 0.01)
        XCTAssertEqual(high, 0.943, accuracy: 0.01)
        XCTAssertTrue(CompareRanking.wilson(successes: 0, trials: 0) == (0, 1))
    }

    func testPicksArePrivateAndErasedWithHistory() throws {
        let store = PickStore(paths: paths)
        let stamp = EraseGeneration(paths: paths).capture()
        try store.add(ComparePick(caseID: UUID(), caseRevision: 1, leftKey: "a", rightKey: "b", verdict: .left), begunAt: stamp)
        XCTAssertEqual(store.picks().count, 1)
        let mode = try FileManager.default.attributesOfItem(atPath: paths.privateData.picksFile.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        _ = try PrivateDataEraser(paths: paths).erase(.historyCleared)
        XCTAssertEqual(store.picks(), [])
        XCTAssertFalse(try store.add(ComparePick(caseID: UUID(), caseRevision: 1, leftKey: "a", rightKey: "b", verdict: .left), begunAt: stamp),
                       "a pick shown before the clear isn't saved after it")
    }
}
