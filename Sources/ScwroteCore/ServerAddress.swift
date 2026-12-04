import Foundation

/// Where a model server lives, as the user typed it, normalized to the base
/// of its OpenAI-style API (`…/v1`).
public struct ServerAddress: Equatable, Sendable {
    /// The server's API root; always ends in `/v1`.
    public let baseURL: URL

    /// Accepts `host:port`, `http://host`, `https://host/v1` and the like.
    /// The scheme and host are lowercased, so `HTTP://Jethro` and `jethro`
    /// are the same server (with the same key). Returns nil for an empty
    /// address or a scheme other than http/https.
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
        parts.percentEncodedHost = parts.percentEncodedHost?.lowercased()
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

    /// Whether a key sent to this server crosses the network unencrypted: the
    /// address is `http` and the host is not on this Mac or the local network.
    public var sendsKeyInTheClear: Bool {
        baseURL.scheme == "http" && !Self.isLocalNetwork(host: host)
    }

    /// Whether `host` names this Mac or a machine on the local network:
    /// loopback, private IPv4 (10/8, 172.16/12, 192.168/16), link-local
    /// (169.254/16, fe80::/10), unique-local IPv6 (fc00::/7), a `.local`
    /// (Bonjour) name, or a single-label name such as `jethro`.
    static func isLocalNetwork(host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        if let zone = name.firstIndex(of: "%") { name = String(name[..<zone]) } // fe80::1%en0
        while name.hasSuffix(".") { name.removeLast() }

        var v4 = in_addr()
        if inet_pton(AF_INET, name, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4.s_addr) { Array($0) } // network order
            switch (bytes[0], bytes[1]) {
            case (127, _), (10, _), (192, 168), (169, 254): return true
            case (172, let second): return (16...31).contains(second)
            default: return false
            }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, name, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            let isLinkLocal = bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80
            let isUniqueLocal = bytes[0] & 0xFE == 0xFC
            return isLoopback || isLinkLocal || isUniqueLocal
        }
        return name == "localhost" || name.hasSuffix(".local") || !name.contains(".")
    }

    /// The key under which this server's API key is stored.
    public var keychainAccount: String { baseURL.absoluteString }

    /// Ollama's own model list, beside the OpenAI-style API: the base URL
    /// with its trailing `/v1` replaced by `/api/tags`, so a path prefix
    /// (a server behind a proxy at `/ollama`) is kept.
    var tagsURL: URL {
        var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        parts.path = String(parts.path.dropLast("/v1".count)) + "/api/tags"
        return parts.url!
    }
}
