import Foundation

/// Where a model server lives, as the user typed it, normalized to the base
/// of its OpenAI-style API (`…/v1`).
public struct ServerAddress: Equatable, Sendable {
    /// The server's API root; always ends in `/v1`.
    public let baseURL: URL

    /// Accepts `host:port`, `http://host`, `https://host/v1` and the like.
    /// Returns nil for an empty address or a scheme other than http/https.
    public init?(_ typed: String) {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty
        else { return nil }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/v1") { path += "/v1" }
        parts.scheme = scheme
        parts.path = path
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        guard let url = parts.url else { return nil }
        baseURL = url
    }

    public var host: String { baseURL.host ?? "" }

    /// `host` or `host:port`, for messages and the server's origin.
    public var hostAndPort: String {
        let name = host.contains(":") ? "[\(host)]" : host
        guard let port = baseURL.port else { return name }
        return "\(name):\(port)"
    }

    /// The key under which this server's API key is stored.
    public var keychainAccount: String { baseURL.absoluteString }

    /// The server's root without the `/v1`, for non-OpenAI endpoints.
    var origin: URL {
        var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        parts.path = ""
        return parts.url!
    }
}
