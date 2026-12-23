import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ChatCompletionRequest: Sendable, Equatable {
    public struct Turn: Sendable, Equatable {
        public var user: String
        public var assistant: String

        public init(user: String, assistant: String) {
            self.user = user
            self.assistant = assistant
        }
    }

    public var model: String
    public var systemPrompt: String
    /// Few-shot example exchanges sent between the system prompt and
    /// `userText`.
    public var priorTurns: [Turn]
    public var userText: String
    public var temperature: Double
    public var maxOutputTokens: Int?
    /// Sends `reasoning_effort: "none"` so a reasoning model answers directly.
    public var disableThinking: Bool

    public init(
        model: String,
        systemPrompt: String,
        priorTurns: [Turn] = [],
        userText: String,
        temperature: Double,
        maxOutputTokens: Int?,
        disableThinking: Bool = false
    ) {
        self.model = model
        self.systemPrompt = systemPrompt
        self.priorTurns = priorTurns
        self.userText = userText
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
        self.disableThinking = disableThinking
    }
}

/// The single protocol `ModeRunner` speaks. Swapping a mode between a local
/// Ollama model and a remote provider is a LiteLLM routing change, not a change
/// here.
public protocol ChatCompletionClient: Sendable {
    func complete(_ request: ChatCompletionRequest) async throws -> String
}

/// OpenAI-compatible chat-completions client, pointed at a local LiteLLM proxy
/// by default.
public struct LiteLLMClient: ChatCompletionClient {
    private let endpoint: URL
    private let apiKey: String?
    private let timeout: TimeInterval
    private let session: URLSession

    public init(config: LLMConfig, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        // Checked here as well as in `vox config set`: a hand-edited
        // config.json must not be a way to POST transcripts in cleartext, and
        // failing at construction keeps the request from ever being sent (a
        // mode failure degrades to the raw transcript rather than losing it).
        try config.validateEndpointSecurity()
        guard let endpoint = config.chatCompletionsURL else {
            throw VoxError.llm("llm.base_url is not a valid URL", detail: config.baseURL)
        }
        self.endpoint = endpoint
        let apiKey = config.apiKeyEnvVar.flatMap { environment[$0] }.flatMap { $0.isEmpty ? nil : $0 }
        // A hosted provider answers a keyless request with an opaque 401. The
        // local endpoints Vox defaults to accept one, so only a remote host
        // makes the missing variable an error rather than a valid setup.
        if let envVar = config.apiKeyEnvVar, apiKey == nil,
            !LLMConfig.isLoopback(URL(string: config.baseURL)?.host ?? "")
        {
            throw VoxError.llm(
                "\(envVar) is not set, and \(endpoint.host ?? config.baseURL) needs an API key",
                detail: "Vox reads the key from the environment and never stores it in config.json. "
                    + "Export \(envVar) where Vox runs — for the menu bar app that means the login "
                    + "environment (e.g. `launchctl setenv \(envVar) …`), not just a shell."
            )
        }
        self.apiKey = apiKey
        self.timeout = config.timeoutSeconds
        self.session = URLSession(
            configuration: Self.sessionConfiguration(endpoint: endpoint, timeout: config.timeoutSeconds),
            delegate: NoRedirects.shared, delegateQueue: nil
        )
    }

    static func sessionConfiguration(endpoint: URL, timeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        // A loopback endpoint is reached directly: a system or PAC proxy
        // would otherwise carry the transcript off the Mac.
        if LLMConfig.isLoopback(endpoint.host ?? "") {
            configuration.connectionProxyDictionary = [:]
        }
        return configuration
    }

    /// Refuses every HTTP redirect. A 307/308 replays the POST body, so a
    /// server on a port Vox trusts could otherwise send the transcript to
    /// any host; the 3xx comes back as an error instead.
    final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        static let shared = NoRedirects()

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    public func complete(_ request: ChatCompletionRequest) async throws -> String {
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = timeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        urlRequest.httpBody = try Self.body(for: request)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError where error.code == .timedOut {
            throw VoxError.llm(
                LLMFailureMessage.timeout(endpoint: endpoint.absoluteString, seconds: timeout),
                detail: "A local model that has to load from disk first can easily take longer than "
                    + "that on the first call after it goes idle. Raise llm.timeout_seconds, or keep "
                    + "the model warm (e.g. Ollama's keep_alive)."
            )
        } catch {
            throw VoxError.llm(
                LLMFailureMessage.unreachable(endpoint: endpoint.absoluteString),
                detail: "\(error.localizedDescription) — is the endpoint running?"
            )
        }
        if let httpResponse = response as? HTTPURLResponse, !(200..<300).contains(httpResponse.statusCode) {
            throw VoxError.llm(
                LLMFailureMessage.httpStatus(httpResponse.statusCode),
                detail: (300..<400).contains(httpResponse.statusCode)
                    ? "The endpoint redirected the request\(httpResponse.value(forHTTPHeaderField: "Location").map { " to \($0)" } ?? ""). "
                        + "Vox never follows a redirect with a transcript in it; point llm.base_url at the final address."
                    : String(data: data, encoding: .utf8)
            )
        }
        return try Self.text(fromResponse: data)
    }

    static func body(for request: ChatCompletionRequest) throws -> Data {
        var payload: [String: Any] = [
            "model": request.model,
            "temperature": request.temperature,
            "messages": [["role": "system", "content": request.systemPrompt]]
                + request.priorTurns.flatMap { turn in
                    [["role": "user", "content": turn.user], ["role": "assistant", "content": turn.assistant]]
                }
                + [["role": "user", "content": request.userText]],
        ]
        if let maxOutputTokens = request.maxOutputTokens {
            payload["max_tokens"] = maxOutputTokens
        }
        if request.disableThinking {
            payload["reasoning_effort"] = "none"
        }
        do {
            return try JSONSerialization.data(withJSONObject: payload)
        } catch {
            throw VoxError.llm("Could not encode the LLM request", detail: String(describing: error))
        }
    }

    static func text(fromResponse data: Data) throws -> String {
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
            }
            let choices: [Choice]?
        }
        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw VoxError.llm(
                LLMFailureMessage.invalidResponse,
                detail: String(data: data, encoding: .utf8)
            )
        }
        guard let content = decoded.choices?.first?.message?.content, !content.isEmpty else {
            throw VoxError.llm(
                LLMFailureMessage.emptyResponse,
                detail: String(data: data, encoding: .utf8)
            )
        }
        return content
    }
}
