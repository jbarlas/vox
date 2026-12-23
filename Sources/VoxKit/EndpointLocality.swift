import Foundation

/// Where an LLM endpoint's requests end up, for privacy decisions.
///
/// A loopback URL is not the same as "on this Mac": a LiteLLM proxy on
/// `127.0.0.1:4000` is loopback and forwards to Groq, Cerebras or any other
/// provider its own config names. So the only loopback endpoints Vox treats as
/// keeping data on the Mac are the local inference servers that can't forward
/// (Ollama on 11434, LM Studio on 1234) and those the user vouches for in
/// `llm.on_device_endpoints`. Any other loopback port is a `.localProxy`: Vox
/// can't see where it sends things, so it is treated as leaving the Mac.
///
/// Two more things count as leaving the Mac even on a recognized port:
/// - an Ollama cloud model (`gpt-oss:120b-cloud`, a `:cloud` tag), which
///   Ollama serves on 11434 but relays to ollama.com;
/// - a host that is only a *name* for loopback (`x.localhost`): it is
///   resolved through DNS or `/etc/hosts` at send time, so only a bare
///   `localhost` or a literal loopback address is trusted.
/// What Vox can't see is a tunnel (`ssh -L 11434:gpu:11434`) or a server
/// that forwards on a recognized port; the README and Privacy & data say so.
///
/// `LLMConfig.isLoopback` still decides transport questions (cleartext
/// `http://` is fine over loopback, a keyless request is fine to a local
/// server, an Ollama warm-up is worth trying); this decides what may be sent.
public enum EndpointLocality: Equatable, Sendable {
    /// A local inference server that can't forward: nothing leaves the Mac.
    case onDevice
    /// A loopback endpoint that may forward off the Mac (a LiteLLM proxy, or
    /// any server Vox doesn't recognize).
    case localProxy(hostPort: String)
    /// A host that isn't this Mac.
    case remote(host: String)
    /// An Ollama cloud model: a loopback endpoint, but the model runs off the
    /// Mac (Ollama relays the request to ollama.com).
    case cloudModel(name: String)

    /// Loopback ports of local servers that only run models on this Mac.
    public static let onDevicePorts: Set<Int> = [11434, 1234]

    public var keepsDataOnDevice: Bool { self == .onDevice }

    /// Classifies `baseURL` for `model`. `onDeviceEndpoints` are base URLs
    /// (or `host:port`) the user has said run models only on this Mac; one
    /// matches the same port on the same loopback host (`localhost`,
    /// `127.0.0.1` and `::1` count as one host), and only ever a loopback
    /// literal. A cloud model is never on this Mac, whatever the endpoint.
    public static func classify(
        _ baseURL: String, model: String? = nil, onDeviceEndpoints: [String] = []
    ) -> EndpointLocality {
        guard let url = URL(string: baseURL), let host = url.host, !host.isEmpty else {
            return .remote(host: baseURL)
        }
        guard isLoopbackLiteral(host) else { return .remote(host: host) }
        if let model, isCloudModel(model) { return .cloudModel(name: model) }
        let port = Self.port(of: url)
        if onDevicePorts.contains(port) { return .onDevice }
        let here = canonicalLoopback(host)
        let vouched = onDeviceEndpoints.compactMap(Self.loopbackEndpoint(ofEntry:))
        if vouched.contains(where: { $0.host == here && $0.port == port }) { return .onDevice }
        return .localProxy(hostPort: "\(host):\(port)")
    }

    /// An Ollama cloud model: its tag is `cloud` or ends in `-cloud`
    /// (`gpt-oss:120b-cloud`, `qwen3-coder:480b-cloud`, `kimi-k2:cloud`), with
    /// or without a LiteLLM `ollama/` / `ollama_chat/` prefix.
    public static func isCloudModel(_ model: String) -> Bool {
        let name = model.trimmingCharacters(in: .whitespaces).lowercased()
        guard let colon = name.lastIndex(of: ":") else { return name.hasSuffix("-cloud") }
        let tag = name[name.index(after: colon)...]
        return tag == "cloud" || tag.hasSuffix("-cloud")
    }

    /// A loopback host written so that no resolver is involved: `localhost`
    /// (which macOS never sends to DNS), `::1`, or a dotted-quad `127.x.x.x`.
    /// `x.localhost` passes `LLMConfig.isLoopback` but not this.
    static func isLoopbackLiteral(_ host: String) -> Bool {
        let host = host.lowercased()
        if host.hasSuffix(".localhost") { return false }
        return LLMConfig.isLoopback(host)
    }

    /// `localhost`, `127.0.0.1` and `::1` are the same server; any other
    /// `127.x.x.x` address is its own.
    static func canonicalLoopback(_ host: String) -> String {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "::1" { return "127.0.0.1" }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        return octets.count == 4 ? octets.map(String.init).joined(separator: ".") : host
    }

    static func port(of url: URL) -> Int {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    /// The port of a vouched-for endpoint, accepting a full URL or a bare
    /// `host:port`. Non-loopback entries are ignored: vouching can't make a
    /// remote host local.
    static func loopbackPort(ofEndpoint entry: String) -> Int? {
        loopbackEndpoint(ofEntry: entry)?.port
    }

    static func loopbackEndpoint(ofEntry entry: String) -> (host: String, port: Int)? {
        let trimmed = entry.trimmingCharacters(in: .whitespaces)
        let withScheme = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let url = URL(string: withScheme), let host = url.host, isLoopbackLiteral(host) else { return nil }
        return (canonicalLoopback(host), port(of: url))
    }
}

extension LLMConfig {
    /// This config with only the fields the LLM pane edits (endpoint, model,
    /// key variable) taken from `edits`. A save applies it to the freshly
    /// read config, so a CLI change to anything else made since (such as
    /// removing an `on_device_endpoints` entry) isn't undone.
    public func withEndpointFields(of edits: LLMConfig) -> LLMConfig {
        var updated = self
        updated.baseURL = edits.baseURL
        updated.model = edits.model
        updated.apiKeyEnvVar = edits.apiKeyEnvVar
        return updated
    }

    /// See `EndpointLocality`.
    public var locality: EndpointLocality {
        EndpointLocality.classify(baseURL, model: model, onDeviceEndpoints: onDeviceEndpoints ?? [])
    }

    /// True only for an endpoint that runs the model on this Mac and can't
    /// forward the request: the test for sending anything private.
    public var keepsDataOnDevice: Bool { locality.keepsDataOnDevice }

    /// Where requests go, for a sentence such as "Transcript text is sent to
    /// …": the host, or for a local proxy its address and what that means.
    public var destinationDescription: String {
        switch locality {
        case .onDevice: return "this Mac"
        case .localProxy(let hostPort): return "\(hostPort) (a local proxy that can forward off this Mac)"
        case .remote(let host): return host
        case .cloudModel(let name): return "ollama.com (\(name) is an Ollama cloud model)"
        }
    }
}
