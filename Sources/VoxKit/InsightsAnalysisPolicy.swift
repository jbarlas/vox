import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// When, and with which model, the Insights analysis pass may run, so it
/// never competes with a dictation for the GPU or for Ollama's memory.
///
/// Two rules, both pure so they can be unit-tested with fakes:
///
/// 1. **Timing** (`InsightsAnalysisTiming`): a background pass never starts
///    while a dictation is recording or processing, nor within
///    `quietPeriod` (2 min) of the last one ending. A dictation starting
///    cancels a pass in flight; the queue resumes after the quiet period
///    (`InsightsAnalysisQueue`, which adds the memory, thermal and idle
///    conditions).
///
/// 2. **Model** (`InsightsAnalysisModelGate`): based on what Ollama has
///    resident (`/api/ps`), never on a guess from config. A loopback pass
///    runs only on a model that is already loaded, or when nothing is
///    loaded at all (so nothing can be evicted). Ollama doesn't report free
///    memory, so "would it fit next to what's loaded" can't be answered and
///    counts as no. This covers every mode, app mode, menu-bar pick and any
///    other Ollama client. With "Same as dictation" (the default) the pass
///    picks whichever of the modes' models is resident; with "Custom" it
///    waits until its own model is resident or Ollama is empty. When
///    `/api/ps` doesn't answer (timeout, error, malformed reply) the pass
///    waits: it fails closed. Connection refused (Ollama not running) and a
///    server without `/api/ps` (404: not Ollama, e.g. LM Studio) can't evict
///    anything in Ollama and run. A local proxy in front of Ollama (LiteLLM)
///    is not seen through.

public enum InsightsAnalysisTiming {
    /// No background pass within this long after a dictation ends.
    public static let quietPeriod: TimeInterval = 120

    /// How long to wait before a background pass may start: `nil` while a
    /// dictation is in progress (the caller re-arms when it finishes),
    /// otherwise the larger of the schedule's own delay and what's left of
    /// the quiet period.
    public static func delay(
        isDictating: Bool,
        lastDictationEnded: Date?,
        now: Date,
        scheduleDelay: TimeInterval,
        quietPeriod: TimeInterval = quietPeriod
    ) -> TimeInterval? {
        guard !isDictating else { return nil }
        let quietLeft = lastDictationEnded.map { max(0, quietPeriod - now.timeIntervalSince($0)) } ?? 0
        return max(max(0, scheduleDelay), quietLeft)
    }
}

public enum AnalysisModelSource: String, Codable, Sendable, CaseIterable {
    /// Whichever of the modes' models Ollama has loaded (recommended).
    case dictation
    /// `insights.analysis_llm` (endpoint override fields).
    case custom
}

/// What `/api/ps` said about a server.
public enum OllamaResidency: Equatable, Sendable {
    /// These models are loaded (may be empty).
    case loaded([String])
    /// Connection refused: no server, so nothing is loaded.
    case notRunning
    /// It answered, but has no `/api/ps` (404/405): not Ollama.
    case notOllama
    /// Timeout, server error or a reply that isn't `/api/ps`'s: unknown.
    case unknown
}

public protocol OllamaLoadedModelsProbe: Sendable {
    func residency(baseURL: String) async -> OllamaResidency
}

/// `GET /api/ps` on the endpoint's native root. Only ever called for a
/// loopback endpoint; loads nothing.
public struct OllamaPSProbe: OllamaLoadedModelsProbe {
    let session: URLSession
    let timeout: TimeInterval

    public init(session: URLSession = .shared, timeout: TimeInterval = 5) {
        self.session = session
        self.timeout = timeout
    }

    public func residency(baseURL: String) async -> OllamaResidency {
        guard let host = URL(string: baseURL)?.host, LLMConfig.isLoopback(host),
            let root = OllamaControl.nativeRoot(for: baseURL)
        else { return .unknown }
        var request = URLRequest(url: root.appendingPathComponent("api/ps"))
        request.timeoutInterval = timeout
        do {
            let (data, response) = try await session.data(for: request)
            return Self.interpret(status: (response as? HTTPURLResponse)?.statusCode, data: data)
        } catch let error as URLError where error.code == .cannotConnectToHost {
            return .notRunning
        } catch {
            return .unknown
        }
    }

    public static func interpret(status: Int?, data: Data) -> OllamaResidency {
        switch status {
        case .some(200..<300): return parse(data).map(OllamaResidency.loaded) ?? .unknown
        case .some(404), .some(405): return .notOllama
        default: return .unknown
        }
    }

    /// `{"models":[{"name":"gemma4:26b","model":"gemma4:26b",...}]}` →
    /// every name and model id given.
    public static func parse(_ data: Data) -> [String]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let models = object["models"] as? [[String: Any]]
        else { return nil }
        return models.flatMap { entry in [entry["name"], entry["model"]].compactMap { $0 as? String } }
    }
}

public enum InsightsAnalysisModelGate {
    public enum Decision: Equatable, Sendable {
        case run(LLMConfig)
        case deferred(AnalysisWaitReason)
    }

    /// One spelling per Ollama model: lowercased, without the default
    /// registry and `library/` namespace, with the implicit `:latest` tag.
    /// A different tag (`gemma4:26b` vs `gemma4:26b-mlx`) is a different
    /// model and stays different: loading it would still evict.
    public static func normalizedModel(_ name: String) -> String {
        var model = name.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["registry.ollama.ai/", "library/"] where model.hasPrefix(prefix) {
            model.removeFirst(prefix.count)
        }
        let last = model.split(separator: "/").last.map(String.init) ?? model
        return last.contains(":") ? model : model + ":latest"
    }

    /// Same Ollama server: both loopback (any loopback spelling) on the
    /// same port.
    public static func sameLoopbackServer(_ a: String, _ b: String) -> Bool {
        guard let ua = URL(string: a), let ub = URL(string: b),
            let ha = ua.host, let hb = ub.host,
            LLMConfig.isLoopback(ha), LLMConfig.isLoopback(hb)
        else { return false }
        return port(ua) == port(ub)
    }

    private static func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }

    /// Picks the model to analyze with from `candidates` (in preference
    /// order), or defers. Asks each loopback server once.
    public static func choose(candidates: [LLMConfig], probe: OllamaLoadedModelsProbe) async -> Decision {
        guard let first = candidates.first else { return .deferred(.ollamaUnreadable) }
        // A hosted endpoint can't evict anything on this Mac.
        if !first.isLoopbackEndpoint { return .run(first) }
        var answers: [(server: String, residency: OllamaResidency)] = []
        func residency(of config: LLMConfig) async -> OllamaResidency {
            if let known = answers.first(where: { sameLoopbackServer($0.server, config.baseURL) }) { return known.residency }
            let answer = await probe.residency(baseURL: config.baseURL)
            answers.append((config.baseURL, answer))
            return answer
        }
        let local = candidates.filter(\.isLoopbackEndpoint)
        // 1. Already resident: costs no memory at all.
        for candidate in local {
            if case .loaded(let names) = await residency(of: candidate),
                Set(names.map(normalizedModel)).contains(normalizedModel(candidate.model))
            {
                return .run(candidate)
            }
        }
        // 2. Nothing there to evict.
        for candidate in local {
            switch await residency(of: candidate) {
            case .loaded(let names) where names.isEmpty: return .run(candidate)
            case .notRunning, .notOllama: return .run(candidate)
            default: continue
            }
        }
        // 3. Wait. Say what's loaded, or that Ollama didn't answer.
        switch await residency(of: first) {
        case .loaded(let names):
            var seen = Set<String>()
            let resident = names.filter { seen.insert(normalizedModel($0)).inserted }
            return .deferred(.modelWouldEvict(analysisModel: first.model, residentModels: resident))
        default:
            return .deferred(.ollamaUnreadable)
        }
    }
}

extension VoxConfig {
    /// The endpoint and model the default dictation mode sends to, or `nil`
    /// when it isn't an LLM mode.
    public var defaultDictationLLM: LLMConfig? {
        guard let mode = mode(named: defaultMode), mode.kind == .llm else { return nil }
        return llm.effective(for: mode)
    }

    /// Every endpoint the pass may use, most preferred first; the gate runs
    /// the first one that is resident (or can't evict anything).
    ///
    /// `.custom` is just the override. `.dictation` is the default mode's
    /// model, then every other LLM mode's (app modes and menu-bar picks use
    /// these), then `llm` itself. A mode on a hosted host other than the
    /// modes' own endpoint is left out: following it would start sending
    /// transcripts somewhere new without being asked.
    public var insightsAnalysisCandidates: [LLMConfig] {
        let settings = insightsSettings
        guard settings.modelSource == .dictation else { return [settings.effectiveLLM(base: llm)] }
        var ordered: [LLMConfig] = []
        if let main = defaultDictationLLM { ordered.append(main) }
        ordered += modes.filter { $0.kind == .llm }.map { llm.effective(for: $0) }
        ordered.append(llm)
        var seen = Set<String>()
        return ordered.filter { candidate in
            guard candidate.isLoopbackEndpoint || candidate.baseURL == llm.baseURL else { return false }
            return seen.insert(candidate.baseURL + "|" + InsightsAnalysisModelGate.normalizedModel(candidate.model)).inserted
        }
    }

    /// Every LLM mode's endpoint and model.
    public var llmModeEndpoints: [LLMConfig] {
        modes.filter { $0.kind == .llm }.map { llm.effective(for: $0) }
    }

    /// The preferred analysis endpoint, for display (the gate may pick
    /// another resident candidate at run time).
    public var insightsAnalysisLLM: LLMConfig {
        insightsAnalysisCandidates.first ?? llm
    }
}
