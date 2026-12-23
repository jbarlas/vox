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

    /// Loopback ports of local servers that only run models on this Mac.
    public static let onDevicePorts: Set<Int> = [11434, 1234]

    public var keepsDataOnDevice: Bool { self == .onDevice }

    /// Classifies `baseURL`. `onDeviceEndpoints` are base URLs (or
    /// `host:port`) the user has said run models only on this Mac; they
    /// match by port, and only ever for a loopback host.
    public static func classify(_ baseURL: String, onDeviceEndpoints: [String] = []) -> EndpointLocality {
        guard let url = URL(string: baseURL), let host = url.host, !host.isEmpty else {
            return .remote(host: baseURL)
        }
        guard LLMConfig.isLoopback(host) else { return .remote(host: host) }
        let port = Self.port(of: url)
        if onDevicePorts.contains(port) { return .onDevice }
        let vouched = onDeviceEndpoints.compactMap(Self.loopbackPort(ofEndpoint:))
        if vouched.contains(port) { return .onDevice }
        return .localProxy(hostPort: "\(host):\(port)")
    }

    static func port(of url: URL) -> Int {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    /// The port of a vouched-for endpoint, accepting a full URL or a bare
    /// `host:port`. Non-loopback entries are ignored: vouching can't make a
    /// remote host local.
    static func loopbackPort(ofEndpoint entry: String) -> Int? {
        let trimmed = entry.trimmingCharacters(in: .whitespaces)
        let withScheme = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let url = URL(string: withScheme), let host = url.host, LLMConfig.isLoopback(host) else { return nil }
        return port(of: url)
    }
}

extension LLMConfig {
    /// See `EndpointLocality`.
    public var locality: EndpointLocality {
        EndpointLocality.classify(baseURL, onDeviceEndpoints: onDeviceEndpoints ?? [])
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
        }
    }
}
