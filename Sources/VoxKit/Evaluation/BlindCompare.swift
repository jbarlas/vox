import Foundation

// Blind A/B: two candidates' outputs for the same dictation, sides shuffled,
// names hidden until after the pick. Picks are the owner's own judgment, so
// no model judge is involved; Bradley–Terry turns them into a ranking.

/// One pick, in `evals/picks.json`. No text: ids and keys only. Derived
/// from history (it names a dictation), so it's erased with it.
public struct ComparePick: Codable, Sendable, Equatable, Identifiable {
    public enum Verdict: String, Codable, Sendable, CaseIterable {
        case left, right, tie
        /// Neither is acceptable: a tie for ranking, flagged for the ideal.
        case bothBad = "both_bad"
    }

    public var id: UUID
    public var at: Date
    public var caseID: UUID
    public var caseRevision: Int
    public var leftKey: String
    public var rightKey: String
    public var verdict: Verdict

    public init(id: UUID = UUID(), at: Date = Date(), caseID: UUID, caseRevision: Int, leftKey: String, rightKey: String, verdict: Verdict) {
        self.id = id
        self.at = at
        self.caseID = caseID
        self.caseRevision = caseRevision
        self.leftKey = leftKey
        self.rightKey = rightKey
        self.verdict = verdict
    }

    enum CodingKeys: String, CodingKey {
        case id, at, caseRevision, leftKey, rightKey, verdict
        case caseID = "caseId"
    }

    /// The winner's key, or nil for a tie or both bad.
    public var winner: String? {
        switch verdict {
        case .left: return leftKey
        case .right: return rightKey
        case .tie, .bothBad: return nil
        }
    }
}

/// A pair to show. `left`/`right` are already shuffled.
public struct ComparePair: Sendable, Equatable {
    public var goldCase: GoldCase
    public var left: EvalOutput
    public var right: EvalOutput
}

public struct PickStore: Sendable {
    public let paths: VoxPaths
    public init(paths: VoxPaths) { self.paths = paths }

    var store: VersionedStore<ComparePick> {
        let files = paths.privateData
        return VersionedStore(file: files.picksFile, lockFile: files.picksLockFile, version: 1, paths: paths)
    }

    public func picks() -> [ComparePick] { store.entries() }

    public enum AddOutcome: Equatable, Sendable {
        case saved
        /// That matchup (this ideal revision, these two candidates) was
        /// already judged, say in another window or terminal: one vote only.
        case alreadyJudged
        /// The ideal shown was removed or revised meanwhile (or history was
        /// cleared while the pair was on screen).
        case idealChanged
        /// History was cleared since `begunAt`.
        case droppedAfterErase
    }

    /// Saves `pick` under the store lock, after checking there that its
    /// matchup isn't judged yet and that the ideal shown still exists at the
    /// revision shown. The eraser deletes gold before picks, so a pick
    /// checked before a clear deletes the ideal is deleted with the picks.
    @discardableResult
    public func add(_ pick: ComparePick, begunAt: EraseStamp) throws -> AddOutcome {
        let gold = GoldStore(paths: paths)
        let key = ComparePairing.judgedKey(pick.caseID, pick.caseRevision, pick.leftKey, pick.rightKey)
        let outcome = try store.update(begunAt: begunAt) { entries -> AddOutcome in
            guard gold.cases().contains(where: { $0.id == pick.caseID && $0.revision == pick.caseRevision }) else {
                return .idealChanged
            }
            guard !entries.contains(where: { ComparePairing.judgedKey($0.caseID, $0.caseRevision, $0.leftKey, $0.rightKey) == key }) else {
                return .alreadyJudged
            }
            entries.append(pick)
            return .saved
        }
        return outcome.value ?? .droppedAfterErase
    }

    /// Drops the picks for removed ideals (`nil`: every pick).
    public func removePicks(forCases caseIDs: Set<UUID>?) {
        guard FileManager.default.fileExists(atPath: paths.privateData.picksFile.path) else { return }
        _ = try? store.update(begunAt: EraseGeneration(paths: paths).capture()) { entries in
            if let caseIDs { entries.removeAll { caseIDs.contains($0.caseID) } } else { entries.removeAll() }
        }
    }

    public func removeAll() throws {
        try store.update(begunAt: EraseGeneration(paths: paths).capture()) { $0.removeAll() }
    }
}

public enum ComparePairing {
    /// The next pair to judge: an ideal with current outputs from two
    /// candidates of its mode whose outputs differ (after normalization;
    /// identical text has nothing to judge). Prefers the candidate pair
    /// with the fewest picks, then the ideal judged least; sides come from
    /// `random`. Nil when nothing is left to compare.
    public static func next<R: RandomNumberGenerator>(
        cases: [GoldCase], outputs: [EvalOutput], candidates: [ResolvedCandidate], picks: [ComparePick],
        skipping: Set<String> = [], fingerprint: (ResolvedCandidate, GoldCase) -> String, using random: inout R
    ) -> ComparePair? {
        let byID = Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.ranAt > b.ranAt ? a : b })
        var pairCounts: [String: Int] = [:]
        var caseCounts: [UUID: Int] = [:]
        var judged = Set<String>()
        for pick in picks {
            pairCounts[pairKey(pick.leftKey, pick.rightKey), default: 0] += 1
            caseCounts[pick.caseID, default: 0] += 1
            judged.insert(judgedKey(pick.caseID, pick.caseRevision, pick.leftKey, pick.rightKey))
        }
        var best: (score: (Int, Int), pair: ComparePair)?
        for goldCase in cases {
            let modeCandidates = candidates.filter { $0.mode.name == goldCase.mode }
            let current = modeCandidates.compactMap { candidate -> EvalOutput? in
                guard let output = byID[EvalOutput.id(candidateKey: candidate.key, caseID: goldCase.id)],
                    EvalSummaries.isCurrent(output, for: goldCase, fingerprint: fingerprint(candidate, goldCase)),
                    let text = output.output, !text.isEmpty
                else { return nil }
                return output
            }
            guard current.count >= 2 else { continue }
            for i in 0..<current.count {
                for j in (i + 1)..<current.count {
                    let a = current[i]
                    let b = current[j]
                    guard !sameForJudging(a.output!, b.output!) else { continue }
                    let key = judgedKey(goldCase.id, goldCase.revision, a.candidateKey, b.candidateKey)
                    guard !judged.contains(key), !skipping.contains(key) else { continue }
                    let score = (pairCounts[pairKey(a.candidateKey, b.candidateKey)] ?? 0, caseCounts[goldCase.id] ?? 0)
                    if best == nil || score < best!.score {
                        best = (score, ComparePair(goldCase: goldCase, left: a, right: b))
                    }
                }
            }
        }
        guard var pair = best?.pair else { return nil }
        if Bool.random(using: &random) { swap(&pair.left, &pair.right) }
        return pair
    }

    public static func next(
        cases: [GoldCase], outputs: [EvalOutput], candidates: [ResolvedCandidate], picks: [ComparePick], skipping: Set<String> = [],
        fingerprint: (ResolvedCandidate, GoldCase) -> String
    ) -> ComparePair? {
        var random = SystemRandomNumberGenerator()
        return next(
            cases: cases, outputs: outputs, candidates: candidates, picks: picks, skipping: skipping, fingerprint: fingerprint,
            using: &random
        )
    }

    /// Nothing to judge between `a` and `b`: they differ only in case,
    /// spacing or punctuation. A sign is not punctuation: "-5" and "5" (or
    /// "+5") give different instructions, so they stay apart.
    public static func sameForJudging(_ a: String, _ b: String) -> Bool {
        BacktrackingSuite.normalize(markingSigns(a)) == BacktrackingSuite.normalize(markingSigns(b))
    }

    static func markingSigns(_ text: String) -> String {
        var result = ""
        var previous: Character?
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            let startsNumber = next.map { $0.isNumber || $0 == "." } ?? false
            let standsAlone = previous.map { !($0.isLetter || $0.isNumber) } ?? true
            if (character == "-" || character == "−" || character == "+"), startsNumber, standsAlone {
                result += character == "+" ? " plus " : " minus "
            } else {
                result.append(character)
            }
            previous = character
        }
        return result
    }

    /// Order-free.
    static func pairKey(_ a: String, _ b: String) -> String { a < b ? "\(a)\u{1}\(b)" : "\(b)\u{1}\(a)" }

    /// What a skip or a pick covers: this ideal revision, these two.
    public static func judgedKey(_ caseID: UUID, _ revision: Int, _ a: String, _ b: String) -> String {
        "\(caseID.uuidString)#\(revision)#\(pairKey(a, b))"
    }
}

/// Bradley–Terry strengths from picks, plus each candidate's head-to-head
/// win rate with a Wilson interval, so a handful of picks doesn't read as a
/// verdict.
public enum CompareRanking {
    public struct Standing: Sendable, Equatable {
        public var key: String
        /// Bradley–Terry strength, normalized so the mean is 1.
        public var strength: Double
        public var picks: Int
        public var wins: Int
        public var losses: Int
        public var ties: Int
        /// Wins plus half the ties, over picks.
        public var winRate: Double
        /// 95% Wilson interval on `winRate`.
        public var low: Double
        public var high: Double
    }

    /// One pseudo-tie against every other candidate keeps a candidate with
    /// no losses from running to infinity.
    public static func standings(_ picks: [ComparePick], keys: [String]) -> [Standing] {
        var all = keys
        for pick in picks {
            for key in [pick.leftKey, pick.rightKey] where !all.contains(key) { all.append(key) }
        }
        guard !all.isEmpty else { return [] }
        let index = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, $0) })
        let n = all.count
        // wins[i][j]: times i beat j (a tie counts half each way).
        var wins = Array(repeating: Array(repeating: 0.0, count: n), count: n)
        for pick in picks {
            guard let l = index[pick.leftKey], let r = index[pick.rightKey], l != r else { continue }
            switch pick.verdict {
            case .left: wins[l][r] += 1
            case .right: wins[r][l] += 1
            case .tie, .bothBad:
                wins[l][r] += 0.5
                wins[r][l] += 0.5
            }
        }
        for i in 0..<n {
            for j in 0..<n where i != j {
                wins[i][j] += 0.5 / Double(max(1, n - 1))
            }
        }
        // Minorization–maximization (Hunter 2004).
        var strength = Array(repeating: 1.0, count: n)
        for _ in 0..<200 {
            var next = strength
            for i in 0..<n {
                let w = wins[i].reduce(0, +)
                var denominator = 0.0
                for j in 0..<n where j != i {
                    let games = wins[i][j] + wins[j][i]
                    if games > 0 { denominator += games / (strength[i] + strength[j]) }
                }
                next[i] = denominator > 0 ? w / denominator : strength[i]
            }
            let mean = next.reduce(0, +) / Double(n)
            strength = next.map { $0 / mean }
        }
        return all.enumerated().map { i, key in
            let mine = picks.filter { $0.leftKey == key || $0.rightKey == key }
            let won = mine.filter { $0.winner == key }.count
            let tied = mine.filter { $0.winner == nil }.count
            let lost = mine.count - won - tied
            let rate = mine.isEmpty ? 0.5 : (Double(won) + Double(tied) / 2) / Double(mine.count)
            let (low, high) = wilson(successes: Double(won) + Double(tied) / 2, trials: Double(mine.count))
            return Standing(
                key: key, strength: strength[i], picks: mine.count, wins: won, losses: lost, ties: tied,
                winRate: rate, low: low, high: high
            )
        }
        .sorted { $0.strength > $1.strength }
    }

    /// 95% Wilson score interval; (0, 1) with no trials.
    public static func wilson(successes: Double, trials: Double, z: Double = 1.96) -> (Double, Double) {
        guard trials > 0 else { return (0, 1) }
        let p = successes / trials
        let z2 = z * z
        let centre = (p + z2 / (2 * trials)) / (1 + z2 / trials)
        let margin = z * sqrt(p * (1 - p) / trials + z2 / (4 * trials * trials)) / (1 + z2 / trials)
        return (max(0, centre - margin), min(1, centre + margin))
    }
}

extension PrivateDataFiles {
    public var picksFile: URL { evalsDirectory.appendingPathComponent("picks.json") }
    public var picksLockFile: URL { evalsDirectory.appendingPathComponent("picks.lock") }
}
