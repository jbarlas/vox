import XCTest
@testable import VoxKit

/// Offscreen renders never reach a real LLM: a render's config points
/// everywhere at an unreachable port, and the clients refuse while a render
/// runs, whatever the URL.
final class OffscreenRenderTests: XCTestCase {
    override func tearDown() {
        OffscreenRender.isActive = false
        super.tearDown()
    }

    /// A config like the demo seed's: the default local proxy, a mode with
    /// its own endpoint, an Insights analysis override, warming on.
    private func liveConfig() -> VoxConfig {
        var config = VoxConfig()
        config.llm.baseURL = "http://127.0.0.1:11434/v1"
        config.llm.warmOnHotkey = true
        if !config.modes.isEmpty { config.modes[0].baseURL = "http://127.0.0.1:4000/v1" }
        var insights = InsightsConfig()
        insights.llmAnalysis = true
        insights.analysisLLM = AnalysisLLMOverride(baseURL: "http://127.0.0.1:11434/v1")
        config.insights = insights
        return config
    }

    func testSandboxPointsEveryEndpointNowhere() {
        let live = liveConfig()
        XCTAssertFalse(OffscreenRender.isSandboxed(live))
        let sandboxed = OffscreenRender.sandbox(live)
        XCTAssertTrue(OffscreenRender.isSandboxed(sandboxed))
        XCTAssertEqual(sandboxed.llm.baseURL, OffscreenRender.unreachableBaseURL)
        XCTAssertEqual(sandboxed.insights?.analysisLLM?.baseURL, OffscreenRender.unreachableBaseURL)
        XCTAssertEqual(sandboxed.llm.warmOnHotkey, false)
        XCTAssertTrue(sandboxed.modes.allSatisfy { $0.baseURL == nil || $0.baseURL == OffscreenRender.unreachableBaseURL })
        // The pane still shows LLM analysis as on; only the scheduler stops.
        XCTAssertEqual(sandboxed.insights?.llmAnalysis, true)
        XCTAssertEqual(OffscreenRender.sandbox(sandboxed), sandboxed)
        // Effective per-mode and analysis endpoints resolve to the same port.
        for mode in sandboxed.modes {
            XCTAssertEqual(sandboxed.llm.effective(for: mode).baseURL, OffscreenRender.unreachableBaseURL)
        }
        XCTAssertEqual(sandboxed.insightsSettings.effectiveLLM(base: sandboxed.llm).baseURL, OffscreenRender.unreachableBaseURL)
    }

    func testClientsRefuseDuringARender() async throws {
        OffscreenRender.isActive = true
        var llm = VoxConfig().llm
        llm.baseURL = "http://127.0.0.1:11434/v1"
        // A session whose every request fails the test: nothing may be sent.
        let session = URLSession(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FailOnRequest.self]
            return configuration
        }())
        do {
            _ = try await ModelListClient(config: llm, session: session).listModels()
            XCTFail("model list ran during a render")
        } catch let error as OffscreenRender.Blocked {
            XCTAssertEqual(error, OffscreenRender.Blocked())
        }
        do {
            _ = try await LiteLLMClient(config: llm).complete(ChatCompletionRequest(model: "phi4-mini", systemPrompt: "", userText: "synthetic", temperature: 0, maxOutputTokens: nil))
            XCTFail("chat completion ran during a render")
        } catch is OffscreenRender.Blocked {}
        let preload = await OllamaControl.preload(config: llm)
        XCTAssertNil(preload, "Ollama preload ran during a render")
        XCTAssertEqual(FailOnRequest.requests, 0)
    }
}

/// Counts (and fails) any request a test lets through.
final class FailOnRequest: URLProtocol {
    nonisolated(unsafe) static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { requests += 1; return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
