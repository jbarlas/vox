import Foundation

/// One candidate's output for one ideal, cached in `evals/outputs.json`. It
/// holds model output for a real dictation, so it is private data derived
/// from history: 0600, erased with history, never sent anywhere.
public struct EvalOutput: Codable, Sendable, Equatable, Identifiable {
    /// `candidateKey#caseID`.
    public var id: String
    public var candidateKey: String
    public var caseID: UUID
    /// The ideal's revision it was scored against; a revised ideal makes
    /// the output stale.
    public var caseRevision: Int
    public var output: String?
    public var error: String?
    public var latencyMs: Int
    public var score: EvalScore?
    public var ranAt: Date
    /// The first request after the model was loaded.
    public var cold: Bool?
    /// `EvalFingerprint` of everything the output and its score depend on
    /// beyond the candidate key (the ideal's text and transcript, the
    /// endpoint and generation settings, the glossary, the guard). A change
    /// to any of them makes the output stale. `nil` (older files) is stale.
    public var inputsHash: String?
    /// The request failed for a reason that isn't the model's (a timeout, a
    /// lost or refused connection, a busy server): it's tried again, up to
    /// `EvalRetry.maxAttempts` times, before the failure counts.
    public var retryable: Bool?
    /// Requests made for this output with these inputs; `nil` is one.
    public var attempts: Int?

    public init(
        candidateKey: String, caseID: UUID, caseRevision: Int, output: String?, error: String?, latencyMs: Int,
        score: EvalScore?, ranAt: Date, cold: Bool? = nil, inputsHash: String? = nil, retryable: Bool? = nil,
        attempts: Int? = nil
    ) {
        self.id = Self.id(candidateKey: candidateKey, caseID: caseID)
        self.candidateKey = candidateKey
        self.caseID = caseID
        self.caseRevision = caseRevision
        self.output = output
        self.error = error
        self.latencyMs = latencyMs
        self.score = score
        self.ranAt = ranAt
        self.cold = cold
        self.inputsHash = inputsHash
        self.retryable = retryable
        self.attempts = attempts
    }

    /// A transient failure that will be tried again: neither a score nor a
    /// failure yet.
    public var awaitingRetry: Bool {
        retryable == true && (attempts ?? 1) < EvalRetry.maxAttempts
    }

    public static func id(candidateKey: String, caseID: UUID) -> String { "\(candidateKey)#\(caseID.uuidString)" }

    // An acronym doesn't survive VoxJSON's snake_case round trip on its own.
    enum CodingKeys: String, CodingKey {
        case id, candidateKey, caseRevision, output, error, latencyMs, score, ranAt, cold, inputsHash, retryable, attempts
        case caseID = "caseId"
    }
}

/// Retrying requests that failed for a reason that isn't the model's. A
/// timeout or a dropped connection says nothing about the candidate, so
/// saving it as final would count against the model forever (until its
/// inputs change). A real model error (an HTTP 4xx, an empty or invalid
/// reply) is final at once.
public enum EvalRetry {
    public static let maxAttempts = 3
    /// The wait after the `attempt`th failed request: 10 minutes, then 40.
    public static func delay(afterAttempt attempt: Int) -> TimeInterval {
        600 * pow(4, Double(max(attempt, 1) - 1))
    }

    /// When `output` may be requested again, or `nil` if it's settled.
    public static func retryAt(_ output: EvalOutput) -> Date? {
        guard output.awaitingRetry else { return nil }
        return output.ranAt.addingTimeInterval(delay(afterAttempt: output.attempts ?? 1))
    }

    /// Timeouts, unreachable or dropped connections, and a busy or
    /// failing server (HTTP 408, 429, 5xx).
    public static func isTransient(_ error: Error) -> Bool {
        if let url = error as? URLError {
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet,
                    .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed].contains(url.code)
        }
        guard let vox = error as? VoxError else { return false }
        if vox.code == .timeout { return true }
        guard vox.code == .llm else { return false }
        if vox.message.contains(LLMFailureMessage.timeoutMarker) || vox.message.hasPrefix(LLMFailureMessage.unreachablePrefix) {
            return true
        }
        if vox.message.hasPrefix(LLMFailureMessage.httpStatusPrefix),
           let status = Int(vox.message.dropFirst(LLMFailureMessage.httpStatusPrefix.count)) {
            return status == 408 || status == 429 || (500..<600).contains(status)
        }
        return false
    }
}

/// A finished batch, in `evals/runs.jsonl`: aggregates only, no text, so
/// trends survive across runs.
public struct EvalRunRecord: Codable, Sendable, Equatable {
    public enum Trigger: String, Codable, Sendable { case scheduled, manual }
    public var at: Date
    public var trigger: Trigger
    public var candidateKey: String
    public var mode: String
    public var model: String
    public var promptLabel: String
    public var corpusVersion: String
    public var cases: Int
    public var errors: Int
    public var meanSimilarity: Double?
    public var p50LatencyMs: Int?
    /// The batch stopped early (the owner came back, a dictation started).
    public var interrupted: Bool?

    public init(
        at: Date, trigger: Trigger, candidateKey: String, mode: String, model: String, promptLabel: String,
        corpusVersion: String, cases: Int, errors: Int, meanSimilarity: Double?, p50LatencyMs: Int?, interrupted: Bool? = nil
    ) {
        self.at = at
        self.trigger = trigger
        self.candidateKey = candidateKey
        self.mode = mode
        self.model = model
        self.promptLabel = promptLabel
        self.corpusVersion = corpusVersion
        self.cases = cases
        self.errors = errors
        self.meanSimilarity = meanSimilarity
        self.p50LatencyMs = p50LatencyMs
        self.interrupted = interrupted
    }
}

public struct EvalResultsStore: Sendable {
    public let paths: VoxPaths
    public init(paths: VoxPaths) { self.paths = paths }

    /// Both are dropped by Clear history and by their own Delete
    /// (`.evalResults`), so a batch that began before either can't write
    /// them back.
    static let eraseScopes: Set<EraseScope> = [.history, .evalResults]

    var outputs: VersionedStore<EvalOutput> {
        let files = paths.privateData
        return VersionedStore(
            file: files.evalOutputsFile, lockFile: files.evalOutputsLockFile, version: 1, paths: paths, eraseScopes: Self.eraseScopes
        )
    }

    var runs: JSONLLog<EvalRunRecord> {
        let files = paths.privateData
        return JSONLLog(file: files.evalRunsLog, lockFile: files.evalRunsLockFile, paths: paths, eraseScopes: Self.eraseScopes)
    }

    public func allOutputs() -> [EvalOutput] { outputs.entries() }
    public func runHistory() -> [EvalRunRecord] { runs.entries() }

    /// Files `results` (replacing older ones for the same pair) and drops
    /// outputs for ideals that no longer exist. Dropped after an erase.
    @discardableResult
    public func record(_ results: [EvalOutput], keepingCases caseIDs: Set<UUID>, begunAt: EraseStamp) throws -> Bool {
        let outcome = try outputs.update(begunAt: begunAt) { entries in
            let replaced = Set(results.map(\.id))
            entries.removeAll { replaced.contains($0.id) || !caseIDs.contains($0.caseID) }
            entries.append(contentsOf: results)
        }
        return outcome.didWrite
    }

    /// Logs a finished candidate run. `begunAt` is the batch's stamp: a run
    /// whose outputs an erase dropped isn't logged either.
    public func appendRun(_ record: EvalRunRecord, begunAt: EraseStamp) {
        _ = try? runs.append(record, begunAt: begunAt)
    }

    /// Drops the cached outputs for `caseIDs` (the ideals were removed), or
    /// every output when `nil` (they all were). The run log keeps only
    /// aggregates, so it stays.
    public func removeOutputs(forCases caseIDs: Set<UUID>?) {
        guard FileManager.default.fileExists(atPath: paths.privateData.evalOutputsFile.path) else { return }
        _ = try? outputs.update(begunAt: EraseGeneration(paths: paths).capture()) { entries in
            if let caseIDs { entries.removeAll { caseIDs.contains($0.caseID) } } else { entries.removeAll() }
        }
    }

    /// Privacy & data, the Evaluation pane and `vox eval reset`: every
    /// cached output and the run log. An erase (`.evalResultsDeleted`), so a
    /// batch still running drops what it would have written.
    public func removeAll() throws {
        try PrivateDataEraser(paths: paths).erase(.evalResultsDeleted)
    }
}

/// One candidate's standing on the current ideals.
public struct EvalSummary: Sendable, Equatable {
    public var candidate: ResolvedCandidate
    /// Ideals for this mode.
    public var cases: Int
    /// Ideals with a current output (scored on the latest revision).
    public var scored: Int
    public var failed: Int
    public var errors: Int
    public var meanSimilarity: Double?
    public var p50LatencyMs: Int?
    public var coldLatencyMs: Int?
    public var lastRun: Date?
    /// Per scenario (`GoldCase.scenario`): mean similarity and errors.
    public var scenarios: [Scenario]

    public struct Scenario: Sendable, Equatable {
        public var name: String
        public var scored: Int
        public var errors: Int
        public var meanSimilarity: Double?
    }

    public var stale: Int { cases - scored }
    public var complete: Bool { cases > 0 && scored == cases }
    /// Errors per 10 ideals, so candidates with different coverage compare.
    public var errorsPer10: Double? { scored > 0 ? Double(errors) * 10 / Double(scored) : nil }
}

public enum EvalSummaries {
    /// Whether `output` is current for `goldCase`: scored on its revision,
    /// with the same inputs (`fingerprint`, from `EvalEngine.fingerprints`).
    public static func isCurrent(_ output: EvalOutput?, for goldCase: GoldCase, fingerprint: String) -> Bool {
        guard let output else { return false }
        return output.caseRevision == goldCase.revision && output.inputsHash == fingerprint
    }

    public static func summarize(
        candidates: [ResolvedCandidate], cases: [GoldCase], outputs: [EvalOutput],
        fingerprint: (ResolvedCandidate, GoldCase) -> String
    ) -> [EvalSummary] {
        let byID = Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.ranAt > b.ranAt ? a : b })
        return candidates.map { candidate in
            let modeCases = cases.filter { $0.mode == candidate.mode.name }
            let current = modeCases.compactMap { goldCase -> (GoldCase, EvalOutput)? in
                let output = byID[EvalOutput.id(candidateKey: candidate.key, caseID: goldCase.id)]
                guard isCurrent(output, for: goldCase, fingerprint: fingerprint(candidate, goldCase)), let output,
                      !output.awaitingRetry else { return nil }
                return (goldCase, output)
            }
            let scores = current.compactMap(\.1.score)
            let latencies = current.filter { $0.1.error == nil && $0.1.cold != true }.map(\.1.latencyMs)
            let cold = current.filter { $0.1.cold == true }.map(\.1.latencyMs)
            var scenarioNames: [String] = []
            for (goldCase, _) in current where !scenarioNames.contains(goldCase.scenario) { scenarioNames.append(goldCase.scenario) }
            let scenarios = scenarioNames.map { name -> EvalSummary.Scenario in
                let inScenario = current.filter { $0.0.scenario == name }
                let scored = inScenario.compactMap(\.1.score)
                return EvalSummary.Scenario(
                    name: name, scored: inScenario.count,
                    errors: scored.reduce(0) { $0 + $1.errorCount } + inScenario.filter { $0.1.score == nil }.count,
                    meanSimilarity: mean(scored.map(\.similarity))
                )
            }
            return EvalSummary(
                candidate: candidate,
                cases: modeCases.count,
                scored: current.count,
                failed: current.filter { $0.1.score == nil }.count,
                // A failed request is an error too.
                errors: scores.reduce(0) { $0 + $1.errorCount } + current.filter { $0.1.score == nil }.count,
                meanSimilarity: mean(scores.map(\.similarity)),
                p50LatencyMs: latencies.isEmpty ? nil : ModeEval.percentile(latencies, 50),
                coldLatencyMs: cold.isEmpty ? nil : ModeEval.percentile(cold, 50),
                lastRun: current.map(\.1.ranAt).max(),
                scenarios: scenarios
            )
        }
    }

    static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}

/// What the engine suggests for one mode. It never changes anything.
public struct EvalRecommendation: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// The live model and prompt are best (or nothing beats them clearly).
        case keep
        /// Same model, a different prompt version.
        case reprompt
        /// A different model (with its prompt version).
        case switchModel
        /// Not enough ideals or runs to say.
        case needsData
    }

    public var mode: String
    public var kind: Kind
    public var best: ResolvedCandidate?
    public var message: String
}

public enum EvalRecommender {
    /// Fewer than this many scored ideals and the engine doesn't judge.
    public static let minimumCases = 5
    /// How much better a challenger's similarity must be.
    public static let similarityMargin = 0.02

    public static func recommend(_ summaries: [EvalSummary]) -> [EvalRecommendation] {
        var modes: [String] = []
        for summary in summaries where !modes.contains(summary.candidate.mode.name) { modes.append(summary.candidate.mode.name) }
        return modes.map { mode in
            let group = summaries.filter { $0.candidate.mode.name == mode }
            let name = InsightsFormatName.mode(mode)
            guard let live = group.first(where: \.candidate.isLive) else {
                return EvalRecommendation(mode: mode, kind: .needsData, best: nil, message: "\(name) has no live candidate.")
            }
            guard live.cases >= minimumCases else {
                let missing = minimumCases - live.cases
                return EvalRecommendation(
                    mode: mode, kind: .needsData, best: nil,
                    message: "\(name): save \(missing) more ideal\(missing == 1 ? "" : "s") before Vox compares models and prompts."
                )
            }
            let ready = group.filter { $0.scored >= minimumCases && $0.scored * 10 >= $0.cases * 8 }
            guard ready.contains(where: { $0.candidate.key == live.candidate.key }), ready.count > 1 else {
                return EvalRecommendation(
                    mode: mode, kind: .needsData, best: nil,
                    message: group.count < 2
                        ? "\(name): add a model or prompt version to compare with what it uses now."
                        : "\(name): waiting for runs to cover most ideals."
                )
            }
            let liveRate = live.errorsPer10 ?? 0
            let liveSimilarity = live.meanSimilarity ?? 0
            let better = ready.filter { summary in
                summary.candidate.key != live.candidate.key
                    && (summary.errorsPer10 ?? .infinity) <= liveRate
                    && (summary.meanSimilarity ?? 0) >= liveSimilarity + similarityMargin
            }
            guard let best = better.max(by: { ($0.meanSimilarity ?? 0, -($0.errorsPer10 ?? 0)) < ($1.meanSimilarity ?? 0, -($1.errorsPer10 ?? 0)) }) else {
                return EvalRecommendation(
                    mode: mode, kind: .keep, best: live.candidate,
                    message: "\(name): \(live.candidate.title) is still the best match for your ideals."
                )
            }
            let gain = Int((((best.meanSimilarity ?? 0) - liveSimilarity) * 100).rounded())
            let errorsNote = (best.errorsPer10 ?? 0) < liveRate ? " and fewer rule errors" : ""
            if best.candidate.model == live.candidate.model {
                return EvalRecommendation(
                    mode: mode, kind: .reprompt, best: best.candidate,
                    message: "\(name): the prompt “\(best.candidate.promptLabel)” on \(best.candidate.model) matches your ideals \(gain) points better\(errorsNote), with no model change."
                )
            }
            return EvalRecommendation(
                mode: mode, kind: .switchModel, best: best.candidate,
                message: "\(name): \(best.candidate.title) matches your ideals \(gain) points better than \(live.candidate.model)\(errorsNote)."
            )
        }
    }
}

/// Display names for modes, shared by VoxKit messages ("Smooth").
public enum InsightsFormatName {
    public static func mode(_ name: String) -> String {
        name.prefix(1).uppercased() + name.dropFirst()
    }
}
