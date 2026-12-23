import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Ollama's native model-lifecycle calls, which the OpenAI-compatible
/// endpoint doesn't expose: load a model ahead of use, or unload it. Only
/// ever sent to a loopback endpoint; against anything that isn't Ollama
/// (e.g. LiteLLM) the request simply fails and is ignored.
public enum OllamaControl {
    /// `http://127.0.0.1:11434/v1` → `http://127.0.0.1:11434`.
    public static func nativeRoot(for baseURL: String) -> URL? {
        var trimmed = baseURL
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.hasSuffix("/v1") { trimmed.removeLast(3) }
        return URL(string: trimmed)
    }

    /// The `/api/generate` body that loads (or with `keepAlive` "0",
    /// unloads) `model` without generating anything.
    public static func lifecycleBody(model: String, keepAlive: String?) -> [String: Any] {
        var body: [String: Any] = ["model": model]
        if let keepAlive {
            // Ollama accepts a duration string, or a number of seconds.
            body["keep_alive"] = Int(keepAlive) ?? keepAlive as Any
        }
        return body
    }

    /// Loads `model` so the next request doesn't pay for it. Returns how
    /// long the call took, or nil if it failed or the endpoint isn't local.
    @discardableResult
    public static func preload(config: LLMConfig, model: String? = nil, timeout: TimeInterval = 120) async -> TimeInterval? {
        await send(config: config, model: model ?? config.model, keepAlive: config.keepAlive, timeout: timeout)
    }

    @discardableResult
    public static func unload(config: LLMConfig, model: String) async -> TimeInterval? {
        await send(config: config, model: model, keepAlive: "0", timeout: 30)
    }

    private static func send(config: LLMConfig, model: String, keepAlive: String?, timeout: TimeInterval) async -> TimeInterval? {
        guard !OffscreenRender.isActive else { return nil }
        guard config.isLoopbackEndpoint, let root = nativeRoot(for: config.baseURL) else { return nil }
        var request = URLRequest(url: root.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: lifecycleBody(model: model, keepAlive: keepAlive)) else {
            return nil
        }
        request.httpBody = body
        let clock = Date()
        guard let (_, response) = try? await URLSession.shared.data(for: request),
            let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        return Date().timeIntervalSince(clock)
    }
}
