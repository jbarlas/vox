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
/// 2. **Model** (`InsightsAnalysisModelGate`): by default the pass uses the
///    same model as the default dictation mode (`AnalysisModelSource
///    .dictation`), so it can only ever reuse a model that is already
///    loaded and never makes Ollama evict the dictation model. With a
///    custom analysis model on the same loopback Ollama as the dictation
///    model, Vox asks Ollama what's loaded (`/api/ps`) first: if the
///    dictation model is loaded and the analysis model isn't, loading it
///    could evict the dictation model. Ollama doesn't report free memory,
///    so Vox can't tell whether it would, and defers the pass (rows stay
///    pending and are retried on the next idle pass). When `/api/ps` can't
///    be read at all (not Ollama, e.g. LiteLLM, or Ollama is down) there's
///    no Ollama eviction to avoid and the pass runs as before.
public enum AnalysisModelSource: String, Codable, Sendable, CaseIterable {
    /// The default dictation mode's model and endpoint (recommended).
    case dictation
    /// `insights.analysis_llm` (endpoint override fields).
    case custom
}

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

/// What Ollama has in memory, by model name. `nil` means it couldn't be
/// read (not Ollama, unreachable, or a malformed reply).
public protocol OllamaLoadedModelsProbe: Sendable {
    func loadedModels(baseURL: String) async -> [String]?
}

/// `GET /api/ps` on the endpoint's native root. Only ever called for a
/// loopback endpoint (`InsightsAnalysisModelGate` checks first).
public struct OllamaPSProbe: OllamaLoadedModelsProbe {
    let session: URLSession
    let timeout: TimeInterval

    public init(session: URLSession = .shared, timeout: TimeInterval = 3) {
        self.session = session
        self.timeout = timeout
    }

    public func loadedModels(baseURL: String) async -> [String]? {
        guard let host = URL(string: baseURL)?.host, LLMConfig.isLoopback(host),
            let root = OllamaControl.nativeRoot(for: baseURL)
        else { return nil }
        var request = URLRequest(url: root.appendingPathComponent("api/ps"))
        request.timeoutInterval = timeout
        guard let (data, response) = try? await session.data(for: request),
            let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        return Self.parse(data)
    }

    /// `{"models":[{"name":"gemma4:26b","model":"gemma4:26b",...}]}` → names.
    public static func parse(_ data: Data) -> [String]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let models = object["models"] as? [[String: Any]]
        else { return nil }
        return models.compactMap { ($0["name"] as? String) ?? ($0["model"] as? String) }
    }
}

public enum InsightsAnalysisModelGate {
    public enum Decision: Equatable, Sendable {
        case run
        /// Loading `analysisModel` could evict `dictationModel`.
        case deferred(analysisModel: String, dictationModel: String)

        public var message: String? {
            guard case .deferred(let analysis, let dictation) = self else { return nil }
            return "Waiting: loading \(analysis) could unload \(dictation), which dictation uses. "
                + "Choose “Same as dictation” to analyze with the loaded model."
        }
    }

    /// Ollama's names carry a tag; a config's may not ("phi4-mini" is
    /// "phi4-mini:latest").
    public static func normalizedModel(_ name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespaces).lowercased()
        let lastComponent = lower.split(separator: "/").last.map(String.init) ?? lower
        return lastComponent.contains(":") ? lower : lower + ":latest"
    }

    /// Same Ollama server: both loopback (any loopback spelling) on the
    /// same port.
    public static func sameLoopbackServer(_ a: String, _ b: String) -> Bool {
        guard let ua = URL(string: a), let ub = URL(string: b),
            let ha = ua.host, let hb = ub.host,
            LLMConfig.isLoopback(ha), LLMConfig.isLoopback(hb)
        else { return false }
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return port(ua) == port(ub)
    }

    /// Whether the pass may run now with `analysis`, given the model the
    /// default dictation mode uses (`nil` if it isn't an LLM mode).
    public static func decide(
        analysis: LLMConfig,
        dictation: LLMConfig?,
        probe: OllamaLoadedModelsProbe
    ) async -> Decision {
        guard let dictation,
            normalizedModel(analysis.model) != normalizedModel(dictation.model),
            sameLoopbackServer(analysis.baseURL, dictation.baseURL)
        else { return .run }
        guard let loaded = await probe.loadedModels(baseURL: dictation.baseURL) else { return .run }
        return decide(analysisModel: analysis.model, dictationModel: dictation.model, loaded: loaded)
    }

    /// The pure core: given what's loaded, run or defer.
    public static func decide(analysisModel: String, dictationModel: String, loaded: [String]) -> Decision {
        let names = Set(loaded.map(normalizedModel))
        // Nothing to evict, or the analysis model is already resident.
        if !names.contains(normalizedModel(dictationModel)) || names.contains(normalizedModel(analysisModel)) {
            return .run
        }
        return .deferred(analysisModel: analysisModel, dictationModel: dictationModel)
    }
}

extension VoxConfig {
    /// The endpoint and model the default dictation mode sends to, or `nil`
    /// when it isn't an LLM mode.
    public var defaultDictationLLM: LLMConfig? {
        guard let mode = mode(named: defaultMode), mode.kind == .llm else { return nil }
        return llm.effective(for: mode)
    }

    /// The endpoint the Insights analysis pass talks to.
    ///
    /// `.dictation` uses the default dictation mode's model when that mode
    /// runs on this Mac or on the modes' own endpoint. A default mode
    /// pointed at some other hosted provider is not followed: that would
    /// start sending transcripts somewhere new without being asked. Then,
    /// or when the default mode isn't an LLM mode, it's `llm` as is.
    public var insightsAnalysisLLM: LLMConfig {
        let settings = insightsSettings
        switch settings.modelSource {
        case .custom:
            return settings.effectiveLLM(base: llm)
        case .dictation:
            guard let dictation = defaultDictationLLM,
                dictation.isLoopbackEndpoint || dictation.baseURL == llm.baseURL
            else { return llm }
            return dictation
        }
    }
}
