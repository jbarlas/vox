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
        /// `EvalFingerprint` per `candidateKey#caseID`, as a batch would run
        /// it today: which outputs are current.
        var fingerprints: [String: String] = [:]

        func fingerprint(_ candidate: ResolvedCandidate, _ goldCase: GoldCase) -> String {
            fingerprints[EvalOutput.id(candidateKey: candidate.key, caseID: goldCase.id)] ?? ""
        }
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
            // The pair on screen stays (picked or not) while what it shows
            // still exists; deleted results or a changed ideal replace it.
            if let pair = self.pair, Self.stillShows(pair, in: snapshot) {
                // keep it
            } else {
                self.nextPair()
            }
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
        let fingerprint = EvalEngine(paths: paths, config: config).fingerprints()
        for candidate in snapshot.candidates {
            for goldCase in snapshot.cases where goldCase.mode == candidate.mode.name {
                snapshot.fingerprints[EvalOutput.id(candidateKey: candidate.key, caseID: goldCase.id)] = fingerprint(candidate, goldCase)
            }
        }
        let current = snapshot
        snapshot.summaries = EvalSummaries.summarize(
            candidates: snapshot.candidates, cases: snapshot.cases, outputs: snapshot.outputs, fingerprint: current.fingerprint
        )
        snapshot.recommendations = EvalRecommender.recommend(snapshot.summaries)
        snapshot.picks = PickStore(paths: paths).picks()
        snapshot.standings = CompareRanking.standings(snapshot.picks, keys: snapshot.candidates.map(\.key))
        return snapshot
    }

    func candidate(_ key: String) -> ResolvedCandidate? { snapshot.candidates.first { $0.key == key } }

    /// The ideal (same revision) and both outputs (same text) still exist.
    nonisolated static func stillShows(_ pair: ComparePair, in snapshot: Snapshot) -> Bool {
        guard snapshot.cases.contains(where: { $0.id == pair.goldCase.id && $0.revision == pair.goldCase.revision }) else { return false }
        return [pair.left, pair.right].allSatisfy { shown in
            snapshot.outputs.contains { $0.id == shown.id && $0.output == shown.output && $0.ranAt == shown.ranAt }
        }
    }

    /// After Delete results: nothing deleted stays on screen.
    func resultsDeleted() {
        pair = nil
        revealed = nil
        reload()
    }

    // MARK: Blind compare

    func nextPair() {
        revealed = nil
        pairStamp = EraseGeneration(paths: paths).capture()
        pair = ComparePairing.next(
            cases: snapshot.cases, outputs: snapshot.outputs, candidates: snapshot.candidates,
            picks: snapshot.picks, skipping: skipped, fingerprint: snapshot.fingerprint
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
            switch try PickStore(paths: paths).add(pick, begunAt: pairStamp) {
            case .saved: break
            case .alreadyJudged:
                pickError = "That pair was already judged (in another window?), so this pick wasn't counted twice."
                self.pair = nil
                reload()
                return
            case .idealChanged:
                pickError = "That ideal was changed or removed meanwhile, so the pick wasn't saved."
                self.pair = nil
                reload()
                return
            case .droppedAfterErase:
                pickError = "History was cleared, so that pick wasn't saved."
                self.pair = nil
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
