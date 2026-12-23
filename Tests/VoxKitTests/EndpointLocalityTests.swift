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

    // MARK: Review fixes

    func testOllamaCloudModelsAreNotOnThisMac() {
        for model in ["gpt-oss:120b-cloud", "ollama/qwen3-coder:480b-cloud", "kimi-k2:cloud", "DeepSeek-V3.1:671B-Cloud"] {
            let llm = LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: model, apiKeyEnvVar: nil)
            XCTAssertEqual(llm.locality, .cloudModel(name: model), model)
            XCTAssertFalse(llm.keepsDataOnDevice, model)
        }
        for model in ["gemma4:26b", "phi4-mini", "ollama/llama3.1", "cloudy-model:7b"] {
            XCTAssertTrue(LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: model).keepsDataOnDevice, model)
        }
        // Vouching for the endpoint doesn't vouch for a cloud model on it.
        let vouched = EndpointLocality.classify(
            "http://127.0.0.1:8080/v1", model: "gpt-oss:20b-cloud", onDeviceEndpoints: ["127.0.0.1:8080"]
        )
        XCTAssertEqual(vouched, .cloudModel(name: "gpt-oss:20b-cloud"))
        XCTAssertEqual(
            LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: "gpt-oss:120b-cloud").destinationDescription,
            "ollama.com (gpt-oss:120b-cloud is an Ollama cloud model)"
        )
    }

    func testAModeWithACloudModelIsOffTheMac() {
        let llm = LLMConfig(baseURL: "http://127.0.0.1:11434/v1", model: "gemma4:26b", apiKeyEnvVar: nil)
        var mode = ModeDefinition.smooth
        mode.model = "gpt-oss:120b-cloud"
        XCTAssertFalse(llm.effective(for: mode).keepsDataOnDevice)
    }

    func testLocalhostSubdomainsAreNotTrusted() {
        for url in ["http://x.localhost:11434/v1", "http://evil.com%2elocalhost:11434/v1", "http://ollama.localhost:1234/v1"] {
            XCTAssertFalse(EndpointLocality.classify(url).keepsDataOnDevice, url)
        }
        XCTAssertNil(EndpointLocality.loopbackPort(ofEndpoint: "x.localhost:8080"))
        XCTAssertFalse(
            EndpointLocality.classify("http://x.localhost:8080/v1", onDeviceEndpoints: ["x.localhost:8080"]).keepsDataOnDevice
        )
        var config = VoxConfig()
        XCTAssertThrowsError(try ConfigKeys.set("llm.on_device_endpoints", to: "x.localhost:8080", in: &config))
    }

    func testVouchingMatchesTheSameLoopbackHostAndPort() {
        // localhost, 127.0.0.1 and ::1 are one server.
        XCTAssertEqual(EndpointLocality.classify("http://127.0.0.1:8080/v1", onDeviceEndpoints: ["localhost:8080"]), .onDevice)
        XCTAssertEqual(EndpointLocality.classify("http://[::1]:8080/v1", onDeviceEndpoints: ["127.0.0.1:8080"]), .onDevice)
        // Another 127.x address is another service, even on the same port.
        XCTAssertEqual(
            EndpointLocality.classify("http://127.0.0.2:8080/v1", onDeviceEndpoints: ["127.0.0.1:8080"]),
            .localProxy(hostPort: "127.0.0.2:8080")
        )
        XCTAssertEqual(EndpointLocality.classify("http://127.0.0.2:8080/v1", onDeviceEndpoints: ["127.0.0.2:8080"]), .onDevice)
        XCTAssertEqual(
            EndpointLocality.classify("http://127.0.0.1:8081/v1", onDeviceEndpoints: ["127.0.0.1:8080"]),
            .localProxy(hostPort: "127.0.0.1:8081")
        )
    }

    func testLoopbackRequestsSkipTheSystemProxy() throws {
        let local = LiteLLMClient.sessionConfiguration(endpoint: try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions")), timeout: 5)
        XCTAssertEqual(local.connectionProxyDictionary?.isEmpty, true)
        let remote = LiteLLMClient.sessionConfiguration(endpoint: try XCTUnwrap(URL(string: "https://api.groq.com/v1/chat/completions")), timeout: 5)
        XCTAssertNil(remote.connectionProxyDictionary)
    }

    func testRedirectsAreRefused() throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: ["Location": "https://evil.example/x"]))
        let task = URLSession.shared.dataTask(with: url)
        var followed: URLRequest? = URLRequest(url: url)
        LiteLLMClient.NoRedirects.shared.urlSession(
            URLSession.shared, task: task, willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: try XCTUnwrap(URL(string: "https://evil.example/x")))
        ) { followed = $0 }
        XCTAssertNil(followed)
    }

    func testAMalformedEndpointEntryDoesntFailTheConfig() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vox-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = VoxPaths(supportDirectory: directory)
        let store = ConfigStore(paths: paths)
        try store.save(VoxConfig())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.configFile)) as? [String: Any])
        var llm = try XCTUnwrap(object["llm"] as? [String: Any])
        llm["on_device_endpoints"] = ["127.0.0.1:8080", 9000]
        object["llm"] = llm
        try JSONSerialization.data(withJSONObject: object).write(to: paths.configFile)

        let loaded = try store.load()
        XCTAssertEqual(loaded.llm.onDeviceEndpoints, ["127.0.0.1:8080"])

        // An unrelated save keeps the entry it couldn't read.
        _ = try store.updateIfReadable { $0.model = "base.en" }
        func rawList() throws -> [Any]? {
            let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.configFile)) as? [String: Any]
            return (raw?["llm"] as? [String: Any])?["on_device_endpoints"] as? [Any]
        }
        let kept = try XCTUnwrap(rawList())
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(kept.first as? String, "127.0.0.1:8080")
        XCTAssertEqual((kept.last as? NSNumber)?.intValue, 9000)

        // Clearing the list clears it all.
        _ = try store.updateIfReadable { try ConfigKeys.set("llm.on_device_endpoints", to: "none", in: &$0) }
        XCTAssertNil(try rawList())
        XCTAssertNil(try store.load().llm.onDeviceEndpoints)
    }

    func testLLMPaneSaveKeepsAFreshEndpointList() {
        var cached = LLMConfig(baseURL: "http://127.0.0.1:8080/v1", model: "a")
        cached.onDeviceEndpoints = ["127.0.0.1:8080"]
        // Revoked from the CLI after the pane loaded.
        var fresh = cached
        fresh.onDeviceEndpoints = nil
        var edits = cached
        edits.model = "b"
        let saved = fresh.withEndpointFields(of: edits)
        XCTAssertEqual(saved.model, "b")
        XCTAssertNil(saved.onDeviceEndpoints)
        XCTAssertFalse(saved.keepsDataOnDevice)
    }
}
