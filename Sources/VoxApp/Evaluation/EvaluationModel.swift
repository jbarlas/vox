import Foundation
import VoxKit

/// What the Evaluation views show: ideals, candidates, scores,
/// recommendations and blind picks, read from the scratch-safe stores under
/// `paths` (off the main actor). It never changes a mode's model or prompt.
@MainActor
final class EvaluationModel: ObservableObject {
    struct Snapshot: Sendable {
        var cases: [GoldCase] = []
        var candidates: [ResolvedCandidate] = []
        var problems: [String] = []
        var outputs: [EvalOutput] = []
        var summaries: [EvalSummary] = []
        var recommendations: [EvalRecommendation] = []
        var picks: [ComparePick] = []
        var standings: [CompareRanking.Standing] = []
        var runs: [EvalRunRecord] = []
        var corpusVersion = ""
    }

    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var loaded = false
    /// The pair on screen, sides already shuffled.
    @Published private(set) var pair: ComparePair?
    /// After a pick: which side was which, until Next.
    @Published private(set) var revealed: ComparePick?
    @Published var pickError: String?

    let paths: VoxPaths
    private let loadConfig: () -> VoxConfig
    private var skipped = Set<String>()
    private var pairStamp = EraseStamp()

    init(paths: VoxPaths, loadConfig: @escaping () -> VoxConfig) {
        self.paths = paths
        self.loadConfig = loadConfig
    }

    func reload(then: (() -> Void)? = nil) {
        let paths = paths
        let config = loadConfig()
        Task {
            let snapshot = await Task.detached(priority: .userInitiated) { Self.read(paths: paths, config: config) }.value
            self.snapshot = snapshot
            self.loaded = true
            if self.revealed == nil { self.nextPair() }
            then?()
        }
    }

    nonisolated static func read(paths: VoxPaths, config: VoxConfig) -> Snapshot {
        var snapshot = Snapshot()
        snapshot.cases = GoldStore(paths: paths).cases()
        snapshot.corpusVersion = GoldStore.version(of: snapshot.cases)
        let resolved = EvalEngine(paths: paths, config: config).candidates(cases: snapshot.cases)
        snapshot.candidates = resolved.candidates
        snapshot.problems = resolved.problems
        let results = EvalResultsStore(paths: paths)
        snapshot.outputs = results.allOutputs()
        snapshot.runs = results.runHistory()
        snapshot.summaries = EvalSummaries.summarize(candidates: snapshot.candidates, cases: snapshot.cases, outputs: snapshot.outputs)
        snapshot.recommendations = EvalRecommender.recommend(snapshot.summaries)
        snapshot.picks = PickStore(paths: paths).picks()
        snapshot.standings = CompareRanking.standings(snapshot.picks, keys: snapshot.candidates.map(\.key))
        return snapshot
    }

    func candidate(_ key: String) -> ResolvedCandidate? { snapshot.candidates.first { $0.key == key } }

    // MARK: Blind compare

    func nextPair() {
        revealed = nil
        pairStamp = EraseGeneration(paths: paths).capture()
        pair = ComparePairing.next(
            cases: snapshot.cases, outputs: snapshot.outputs, candidates: snapshot.candidates,
            picks: snapshot.picks, skipping: skipped
        )
    }

    func skip() {
        guard let pair else { return }
        skipped.insert(ComparePairing.judgedKey(pair.goldCase.id, pair.goldCase.revision, pair.left.candidateKey, pair.right.candidateKey))
        nextPair()
    }

    func pick(_ verdict: ComparePick.Verdict) {
        guard let pair, revealed == nil else { return }
        let pick = ComparePick(
            caseID: pair.goldCase.id, caseRevision: pair.goldCase.revision,
            leftKey: pair.left.candidateKey, rightKey: pair.right.candidateKey, verdict: verdict
        )
        do {
            guard try PickStore(paths: paths).add(pick, begunAt: pairStamp) else {
                pickError = "History was cleared, so that pick wasn't saved."
                reload()
                return
            }
            pickError = nil
            revealed = pick
            snapshot.picks.append(pick)
            snapshot.standings = CompareRanking.standings(snapshot.picks, keys: snapshot.candidates.map(\.key))
        } catch {
            pickError = "Couldn't save the pick: \(error.localizedDescription)"
        }
    }

    /// Renders only: show `pair` with `verdict` already picked.
    func previewReveal(_ verdict: ComparePick.Verdict) {
        guard let pair else { return }
        revealed = ComparePick(
            caseID: pair.goldCase.id, caseRevision: pair.goldCase.revision,
            leftKey: pair.left.candidateKey, rightKey: pair.right.candidateKey, verdict: verdict
        )
    }
}
