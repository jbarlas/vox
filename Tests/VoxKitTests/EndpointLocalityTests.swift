import XCTest
@testable import VoxKit

final class EndpointLocalityTests: XCTestCase {
    func testOllamaAndLMStudioOnLoopbackAreOnDevice() {
        for url in ["http://127.0.0.1:11434/v1", "http://localhost:11434/v1", "http://[::1]:11434/v1", "http://127.0.0.1:1234/v1"] {
            XCTAssertEqual(EndpointLocality.classify(url), .onDevice, url)
        }
    }

    func testLiteLLMDefaultIsALocalProxy() {
        XCTAssertEqual(EndpointLocality.classify("http://127.0.0.1:4000/v1"), .localProxy(hostPort: "127.0.0.1:4000"))
        XCTAssertFalse(LLMConfig.default.keepsDataOnDevice, "the default endpoint is LiteLLM, which can forward")
        XCTAssertFalse(LLMConfig(baseURL: LLMProviderCatalog.litellm.baseURL).keepsDataOnDevice)
    }

    func testUnknownLoopbackPortsAreProxies() {
        XCTAssertEqual(EndpointLocality.classify("http://127.0.0.1:8080/v1"), .localProxy(hostPort: "127.0.0.1:8080"))
        XCTAssertEqual(EndpointLocality.classify("http://localhost/v1"), .localProxy(hostPort: "localhost:80"))
    }

    func testRemoteHosts() {
        XCTAssertEqual(EndpointLocality.classify("https://api.groq.com/openai/v1"), .remote(host: "api.groq.com"))
        // Ollama's port on another machine is still another machine.
        XCTAssertEqual(EndpointLocality.classify("http://192.168.1.5:11434/v1"), .remote(host: "192.168.1.5"))
        XCTAssertEqual(EndpointLocality.classify("not a url"), .remote(host: "not a url"))
    }

    func testVouchedLoopbackEndpointsAreOnDevice() {
        let vouched = ["http://127.0.0.1:8080/v1", "localhost:9000"]
        XCTAssertEqual(EndpointLocality.classify("http://127.0.0.1:8080/v1", onDeviceEndpoints: vouched), .onDevice)
        XCTAssertEqual(EndpointLocality.classify("http://localhost:9000/v1", onDeviceEndpoints: vouched), .onDevice)
        XCTAssertEqual(EndpointLocality.classify("http://127.0.0.1:4000/v1", onDeviceEndpoints: vouched), .localProxy(hostPort: "127.0.0.1:4000"))
    }

    func testVouchingCantMakeARemoteHostLocal() {
        XCTAssertNil(EndpointLocality.loopbackPort(ofEndpoint: "https://api.groq.com"))
        XCTAssertEqual(
            EndpointLocality.classify("https://api.groq.com:443/v1", onDeviceEndpoints: ["https://api.groq.com", "127.0.0.1:443"]),
            .remote(host: "api.groq.com")
        )
    }

    func testModeOverrideKeepsTheVouchedList() {
        var llm = LLMConfig(baseURL: "http://127.0.0.1:4000/v1")
        llm.onDeviceEndpoints = ["127.0.0.1:8080"]
        var mode = ModeDefinition.smooth
        mode.baseURL = "http://127.0.0.1:8080/v1"
        XCTAssertTrue(llm.effective(for: mode).keepsDataOnDevice)
        XCTAssertFalse(llm.keepsDataOnDevice)
    }

    func testDestinationDescription() {
        XCTAssertEqual(LLMConfig(baseURL: "http://127.0.0.1:11434/v1").destinationDescription, "this Mac")
        XCTAssertEqual(LLMConfig(baseURL: "http://127.0.0.1:4000/v1").destinationDescription,
                       "127.0.0.1:4000 (a local proxy that can forward off this Mac)")
        XCTAssertEqual(LLMConfig(baseURL: "https://api.groq.com/openai/v1").destinationDescription, "api.groq.com")
    }

    func testConfigKeyRoundTripAndValidation() throws {
        var config = VoxConfig()
        try ConfigKeys.set("llm.on_device_endpoints", to: "http://127.0.0.1:8080/v1, localhost:9000", in: &config)
        XCTAssertEqual(config.llm.onDeviceEndpoints, ["http://127.0.0.1:8080/v1", "localhost:9000"])
        XCTAssertEqual(try ConfigKeys.get("llm.on_device_endpoints", from: config), "http://127.0.0.1:8080/v1, localhost:9000")
        XCTAssertThrowsError(try ConfigKeys.set("llm.on_device_endpoints", to: "https://api.groq.com", in: &config))
        try ConfigKeys.set("llm.on_device_endpoints", to: "none", in: &config)
        XCTAssertNil(config.llm.onDeviceEndpoints)
        XCTAssertEqual(try ConfigKeys.get("llm.on_device_endpoints", from: config), "none")
    }

    func testOldConfigWithoutTheKeyDecodes() throws {
        let json = #"{"base_url":"http://127.0.0.1:11434/v1","model":"m","temperature":0.2,"timeout_seconds":60}"#
        let llm = try VoxJSON.decoder().decode(LLMConfig.self, from: Data(json.utf8))
        XCTAssertNil(llm.onDeviceEndpoints)
        XCTAssertTrue(llm.keepsDataOnDevice)
    }

    func testInsightsDoesNotFollowAModeToALocalProxy() {
        var config = VoxConfig()
        config.llm = LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: "gemma4:26b", apiKeyEnvVar: nil)
        var proxied = ModeDefinition.smooth
        proxied.name = "cloudy"
        proxied.baseURL = "http://127.0.0.1:4000/v1"
        proxied.model = "groq/llama"
        config.modes.append(proxied)
        XCTAssertFalse(config.insightsAnalysisCandidates.contains { $0.baseURL == "http://127.0.0.1:4000/v1" })
    }
}
