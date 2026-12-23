import CryptoKit
import Foundation

/// `evaluation` in config.json: when the engine runs and what it compares.
/// Every field is Optional so older configs decode and older builds keep it.
public struct EvaluationConfig: Codable, Sendable, Equatable {
    public enum Schedule: String, Codable, Sendable, CaseIterable {
        /// Only `vox eval run` (or Run Now in the app).
        case manual
        /// In deep idle: away for 20 minutes or the screen locked, on power.
        case whileAway = "while_away"
        case off
    }

    public var schedule: Schedule?
    /// Extra (model × prompt version) pairs to compare per mode. Each mode's
    /// live model and prompt is always a candidate too.
    public var candidates: [EvalCandidate]?

    public init(schedule: Schedule? = nil, candidates: [EvalCandidate]? = nil) {
        self.schedule = schedule
        self.candidates = candidates
    }

    public var effectiveSchedule: Schedule { schedule ?? .whileAway }
}

/// One candidate to evaluate: a mode, with a model and a prompt version
/// that may differ from what the mode uses today. `nil` means "the mode's
/// own" (its live model or prompt).
public struct EvalCandidate: Codable, Sendable, Equatable, Hashable {
    public var mode: String
    public var model: String?
    /// A `PromptVariant.id` from `evals/prompts.json`.
    public var prompt: String?

    public init(mode: String, model: String? = nil, prompt: String? = nil) {
        self.mode = mode
        self.model = model
        self.prompt = prompt
    }
}

/// A saved prompt version for a mode, to compare against the live one
/// (`evals/prompts.json`). Not private data: it's the owner's own prompt.
public struct PromptVariant: Codable, Sendable, Equatable, Identifiable {
    /// A short slug ("smooth-v8").
    public var id: String
    public var mode: String
    public var label: String
    public var prompt: String
    public var examples: [ModeExample]?
    public var createdAt: Date
    public var notes: String?

    public init(id: String, mode: String, label: String, prompt: String, examples: [ModeExample]? = nil, createdAt: Date = Date(), notes: String? = nil) {
        self.id = id
        self.mode = mode
        self.label = label
        self.prompt = prompt
        self.examples = examples
        self.createdAt = createdAt
        self.notes = notes
    }

    public var hash: String { PromptVariant.hash(prompt: prompt, examples: examples) }

    /// What identifies a prompt version: its text and its worked examples.
    public static func hash(prompt: String, examples: [ModeExample]?) -> String {
        var key = prompt
        for example in examples ?? [] { key += "\u{1}" + example.input + "\u{2}" + example.output }
        return SHA256.hash(data: Data(key.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

/// `evals/prompts.json`.
public struct PromptStore: Sendable {
    public let paths: VoxPaths
    public init(paths: VoxPaths) { self.paths = paths }

    var store: VersionedStore<PromptVariant> {
        let files = paths.privateData
        // The owner's own prompts, not derived from history: no erase scope.
        return VersionedStore(file: files.promptsFile, lockFile: files.promptsLockFile, version: 1, paths: paths, eraseScopes: [])
    }

    public func variants() -> [PromptVariant] { store.entries() }
    public func load() throws -> [PromptVariant] { try store.load().entries }

    /// Adds or replaces the variant with the same id.
    public func save(_ variant: PromptVariant) throws {
        guard !variant.id.isEmpty, variant.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }) else {
            throw VoxError.config("Invalid prompt id '\(variant.id)'", detail: "Use letters, digits, '-', '_' or '.'.")
        }
        guard !variant.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoxError.config("A prompt version can't be empty")
        }
        try store.update(begunAt: EraseStamp()) { entries in
            entries.removeAll { $0.id == variant.id }
            entries.append(variant)
        }
    }

    @discardableResult
    public func remove(_ id: String) throws -> Bool {
        let outcome = try store.update(begunAt: EraseStamp()) { entries -> Bool in
            let before = entries.count
            entries.removeAll { $0.id == id }
            return entries.count != before
        }
        return outcome.value ?? false
    }
}

/// A candidate with everything resolved: the mode definition it runs (its
/// model and prompt applied), the endpoint, and the keys results are filed
/// under.
public struct ResolvedCandidate: Sendable, Equatable {
    public var mode: ModeDefinition
    public var llm: LLMConfig
    public var model: String
    /// "live", or the variant's id.
    public var promptID: String
    /// What the dashboard shows: "Current prompt" or the variant's label.
    public var promptLabel: String
    public var promptHash: String
    /// Whether this is what the mode uses today.
    public var isLive: Bool

    /// Results are filed under this: a changed prompt or model is a new key.
    public var key: String { "\(mode.name)|\(model)|\(promptHash)" }
    public var title: String { "\(model) · \(promptLabel)" }
}

public enum EvalCandidates {
    public static let livePromptID = "live"

    /// Every candidate per LLM mode that has an ideal: the live one first,
    /// then the configured ones, without duplicates. Unknown modes and
    /// prompt ids are reported, not silently dropped.
    public static func resolve(
        config: VoxConfig, prompts: [PromptVariant], modesWithIdeals: Set<String>
    ) -> (candidates: [ResolvedCandidate], problems: [String]) {
        var result: [ResolvedCandidate] = []
        var problems: [String] = []
        var seen = Set<String>()
        func add(_ candidate: ResolvedCandidate) {
            if seen.insert(candidate.key).inserted { result.append(candidate) }
        }
        for name in modesWithIdeals.sorted() {
            guard let mode = config.mode(named: name), mode.kind == .llm else { continue }
            add(live(mode, config: config))
        }
        for wanted in config.evaluation?.candidates ?? [] {
            guard let mode = config.mode(named: wanted.mode) else {
                problems.append("Unknown mode '\(wanted.mode)'")
                continue
            }
            guard mode.kind == .llm else {
                problems.append("'\(wanted.mode)' is not an LLM mode")
                continue
            }
            var definition = mode
            var candidate = live(mode, config: config)
            if let model = wanted.model, !model.isEmpty {
                definition.model = model
                candidate.model = model
                candidate.llm = config.llm.effective(for: definition)
            }
            if let id = wanted.prompt, id != livePromptID {
                guard let variant = prompts.first(where: { $0.id == id }) else {
                    problems.append("Unknown prompt version '\(id)'")
                    continue
                }
                guard variant.mode == mode.name else {
                    problems.append("Prompt version '\(id)' is for \(variant.mode), not \(mode.name)")
                    continue
                }
                definition.prompt = variant.prompt
                if let examples = variant.examples { definition.examples = examples }
                candidate.promptID = variant.id
                candidate.promptLabel = variant.label
                candidate.promptHash = variant.hash
            }
            candidate.mode = definition
            candidate.isLive = candidate.key == live(mode, config: config).key
            add(candidate)
        }
        return (result, problems)
    }

    /// The mode as configured today.
    public static func live(_ mode: ModeDefinition, config: VoxConfig) -> ResolvedCandidate {
        let llm = config.llm.effective(for: mode)
        return ResolvedCandidate(
            mode: mode, llm: llm, model: llm.model, promptID: livePromptID, promptLabel: "Current prompt",
            promptHash: PromptVariant.hash(prompt: mode.prompt ?? "", examples: mode.examples), isLive: true
        )
    }
}

extension PrivateDataFiles {
    public var promptsFile: URL { evalsDirectory.appendingPathComponent("prompts.json") }
    public var promptsLockFile: URL { evalsDirectory.appendingPathComponent("prompts.lock") }
    public var evalOutputsFile: URL { evalsDirectory.appendingPathComponent("outputs.json") }
    public var evalOutputsLockFile: URL { evalsDirectory.appendingPathComponent("outputs.lock") }
    public var evalRunsLog: URL { evalsDirectory.appendingPathComponent("runs.jsonl") }
    public var evalRunsLockFile: URL { evalsDirectory.appendingPathComponent("runs.lock") }
}
