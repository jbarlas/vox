import Foundation

/// Offscreen renders and checks (`--render-insights-snapshots`,
/// `--render-app-modes`) must never reach a real LLM: loading a model in
/// the owner's local Ollama evicts the one they dictate with. Two guards:
///
/// - `sandbox(_:)` points every endpoint in the scratch config (global,
///   per-mode, Insights analysis) at `unreachableBaseURL`, turns off warming
///   and idle analysis; renders apply it after seeding and before saving.
/// - With `isActive` set, `ChatCompletionClient`, `ModelListClient` and
///   `OllamaControl` refuse before building a request, whatever the URL.
public enum OffscreenRender {
    /// Set once at the start of an offscreen render or check process.
    nonisolated(unsafe) public static var isActive = false

    /// Port 9 (discard): nothing listens there on a Mac.
    public static let unreachableBaseURL = "http://127.0.0.1:9/v1"

    public struct Blocked: Error, LocalizedError, Equatable {
        public var errorDescription: String? { "LLM calls are disabled in offscreen renders" }
    }

    /// Whether `home` is the owner's real Vox folder (renders seed and
    /// rewrite their `VOX_HOME`, so they refuse it). Only compares paths.
    public static func isRealSupportDirectory(_ home: String) -> Bool {
        let real = VoxPaths(environment: [:]).supportDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let given = URL(fileURLWithPath: (home as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL.path
        return given == real
    }

    /// Throws `Blocked` while a render is running.
    public static func guardNetwork() throws {
        if isActive { throw Blocked() }
    }

    /// The config a render may save: every LLM endpoint unreachable,
    /// warming off, idle analysis off (the pane still shows "LLM analysis
    /// on" from `llmAnalysis`; only the scheduler is stopped).
    public static func sandbox(_ config: VoxConfig) -> VoxConfig {
        var config = config
        config.llm.baseURL = unreachableBaseURL
        config.llm.warmOnHotkey = false
        config.modes = config.modes.map { mode in
            var mode = mode
            if mode.baseURL != nil { mode.baseURL = unreachableBaseURL }
            return mode
        }
        if var insights = config.insights {
            if insights.analysisLLM?.baseURL != nil { insights.analysisLLM?.baseURL = unreachableBaseURL }
            config.insights = insights
        }
        return config
    }

    /// Whether `config` is safe for a render (what the check asserts).
    public static func isSandboxed(_ config: VoxConfig) -> Bool {
        let urls = [config.llm.baseURL] + config.modes.compactMap(\.baseURL) + [config.insights?.analysisLLM?.baseURL].compactMap { $0 }
        return urls.allSatisfy { $0 == unreachableBaseURL } && config.llm.warmOnHotkey == false
    }
}
