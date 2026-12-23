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

    /// Stand-ins for live endpoints. They differ from `unreachableBaseURL`
    /// as strings, so the rewrite is proven, but are on the same discard port:
    /// no test here ever addresses a real LLM, even if a guard regresses.
    private static let liveStandIn = "http://127.0.0.1:9/live/v1"
    private static let otherStandIn = "http://127.0.0.1:9/other/v1"

    /// A config like the demo seed's: an endpoint, a mode with its own, an
    /// Insights analysis override, warming on.
    private func liveConfig() -> VoxConfig {
        var config = VoxConfig()
        config.llm.baseURL = Self.liveStandIn
        config.llm.warmOnHotkey = true
        if !config.modes.isEmpty { config.modes[0].baseURL = Self.otherStandIn }
        var insights = InsightsConfig()
        insights.llmAnalysis = true
        insights.analysisLLM = AnalysisLLMOverride(baseURL: Self.liveStandIn)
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

    func testRefusesTheRealSupportFolder() {
        let real = VoxPaths(environment: [:]).supportDirectory.path
        XCTAssertTrue(OffscreenRender.isRealSupportDirectory(real))
        XCTAssertTrue(OffscreenRender.isRealSupportDirectory(real + "/"))
        XCTAssertFalse(OffscreenRender.isRealSupportDirectory(NSTemporaryDirectory() + "vox-render-scratch"))
    }

    func testClientsRefuseDuringARender() async throws {
        OffscreenRender.isActive = true
        var llm = VoxConfig().llm
        // The discard port: a regressed guard gets a connection error, not
        // a real model, and the test still fails (it expects `Blocked`).
        llm.baseURL = OffscreenRender.unreachableBaseURL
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
        } catch {
            XCTFail("model list was attempted (\(error)), not refused")
        }
        do {
            _ = try await LiteLLMClient(config: llm).complete(ChatCompletionRequest(model: "phi4-mini", systemPrompt: "", userText: "synthetic", temperature: 0, maxOutputTokens: nil))
            XCTFail("chat completion ran during a render")
        } catch is OffscreenRender.Blocked {
        } catch {
            XCTFail("chat completion was attempted (\(error)), not refused")
        }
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

/// Every network caller in Sources/ checks `OffscreenRender`, so a new one
/// (an LLM probe, a model listing) can't slip past renders. Whichever PR
/// adds a caller adds the guard, or this fails.
final class OffscreenRenderGuardScanTests: XCTestCase {
    /// Downloads a whisper model only when the General pane's button is
    /// pressed; never an LLM, and renders don't press it.
    static let exempt: Set<String> = ["ModelManager.swift"]

    func testEveryURLSessionCallerIsGuarded() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try FileManager.default.subpathsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty)
        var callers: [String] = []
        for file in files.sorted() where !Self.exempt.contains((file as NSString).lastPathComponent) {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            guard text.range(of: #"URLSession|\.data\(for:|dataTask\(|\.download\(|\.upload\("#, options: .regularExpression) != nil else { continue }
            callers.append(file)
            XCTAssertTrue(
                text.contains("OffscreenRender.guardNetwork()") || text.contains("OffscreenRender.isActive"),
                "\(file) uses URLSession but doesn't check OffscreenRender: offscreen renders could reach a real LLM"
            )
        }
        XCTAssertFalse(callers.isEmpty, "the scan found no network callers; is it looking in the right place?")
    }
}
