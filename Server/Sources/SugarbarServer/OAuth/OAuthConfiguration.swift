import Foundation

/// The OAuth 2.1 authorization server is on only when the server knows its public HTTPS URL,
/// because the issuer, the resource and every metadata URL are built from it. TLS is the
/// platform's job (Cloud Run, or a reverse proxy); the server itself speaks plain HTTP.
public struct OAuthConfiguration: Sendable {
    public let publicURL: String
    public var accessTokenLifetime: TimeInterval = 3600
    public var refreshTokenLifetime: TimeInterval = 30 * 24 * 3600
    public var codeLifetime: TimeInterval = 300
    /// Static account tokens on `/mcp` too, not only OAuth tokens (`MCP_ACCOUNT_TOKENS=allow`).
    public var allowAccountTokens = false
    public var limits = Limits()

    public struct Limits: Sendable {
        public var loginFailuresPerAccount = 10
        public var loginFailuresTotal = 50
        public var loginFailureWindow: Duration = .seconds(15 * 60)
        public var authorizePerMinute = 60
        public var tokenPerMinute = 60
        public var mcpPerMinute = 600
    }

    public init(publicURL: String) throws {
        guard let components = URLComponents(string: publicURL),
              components.scheme == "https",
              let host = components.host, !host.isEmpty,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil
        else { throw ConfigurationError.invalid("PUBLIC_URL must be https://host with no path") }
        var origin = "https://\(host.lowercased())"
        if let port = components.port, port != 443 { origin += ":\(port)" }
        self.publicURL = origin
    }

    var issuer: String { publicURL }
    var resource: String { publicURL + "/mcp" }
    var resourceMetadataURL: String { publicURL + "/.well-known/oauth-protected-resource/mcp" }
    var authorizationEndpoint: String { publicURL + "/oauth/authorize" }
    var tokenEndpoint: String { publicURL + "/oauth/token" }
}

/// Claude's published Client ID Metadata Documents. Only these clients may sign in, with the
/// redirect URIs their documents declare, so the server never fetches a client-supplied URL.
struct OAuthClient: Sendable {
    let id: String
    let name: String
    let redirectURIs: [String]
    let loopbackPath: String?

    static let known: [OAuthClient] = [
        OAuthClient(
            id: "https://claude.ai/oauth/mcp-oauth-client-metadata",
            name: "Claude",
            redirectURIs: ["https://claude.ai/api/mcp/auth_callback"],
            loopbackPath: nil
        ),
        OAuthClient(
            id: "https://claude.ai/oauth/claude-code-client-metadata",
            name: "Claude Code",
            redirectURIs: [],
            loopbackPath: "/callback"
        ),
    ]

    static func find(_ id: String?) -> OAuthClient? {
        known.first { $0.id == id }
    }

    /// Loopback redirects match on any port (RFC 8252 §7.3).
    func allows(redirectURI: String) -> Bool {
        if redirectURIs.contains(redirectURI) { return true }
        guard let loopbackPath, let components = URLComponents(string: redirectURI),
              components.scheme == "http",
              components.host == "localhost" || components.host == "127.0.0.1",
              components.path == loopbackPath,
              components.user == nil, components.fragment == nil
        else { return false }
        return true
    }
}
