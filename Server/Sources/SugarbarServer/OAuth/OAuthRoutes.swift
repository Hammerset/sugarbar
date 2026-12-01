import Crypto
import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import PostgresNIO

/// A minimal OAuth 2.1 authorization server for the account owner, as Claude's custom connectors
/// expect it: protected resource and authorization server metadata, an authorization endpoint
/// with a password sign-in page (PKCE S256 required), and a token endpoint for the code and
/// refresh grants. Clients are Claude's published Client ID Metadata Documents only.
struct OAuthRoutes: Sendable {
    let store: OAuthStore
    let limits: RateLimits
    let clients: ClientAddress
    var configuration: OAuthConfiguration { store.configuration }

    static let scope = "mcp"
    static let formLimit = 16 * 1024

    func register(on router: some RouterMethods<AppContext>) {
        router.get(".well-known/oauth-protected-resource/mcp") { _, _ in protectedResourceMetadata() }
        router.get(".well-known/oauth-protected-resource") { _, _ in protectedResourceMetadata() }
        router.get(".well-known/oauth-authorization-server") { _, _ in authorizationServerMetadata() }
        router.get("oauth/authorize") { request, context in try await authorizePage(request: request, context: context) }
        router.post("oauth/authorize") { request, context in try await authorizeSubmit(request: request, context: context) }
        router.post("oauth/token") { request, context in try await token(request: request, context: context) }
    }


    func protectedResourceMetadata() -> Response {
        json(.ok, [
            "resource": .string(configuration.resource),
            "authorization_servers": .array([.string(configuration.issuer)]),
            "scopes_supported": .array([.string(Self.scope)]),
            "bearer_methods_supported": .array([.string("header")]),
            "resource_name": .string("Sugarbar"),
        ])
    }

    func authorizationServerMetadata() -> Response {
        json(.ok, [
            "issuer": .string(configuration.issuer),
            "authorization_endpoint": .string(configuration.authorizationEndpoint),
            "token_endpoint": .string(configuration.tokenEndpoint),
            "response_types_supported": .array([.string("code")]),
            "grant_types_supported": .array([.string("authorization_code"), .string("refresh_token")]),
            "code_challenge_methods_supported": .array([.string("S256")]),
            "token_endpoint_auth_methods_supported": .array([.string("none")]),
            "client_id_metadata_document_supported": .bool(true),
            "scopes_supported": .array([.string(Self.scope)]),
            "authorization_response_iss_parameter_supported": .bool(true),
        ])
    }


    struct AuthorizationRequest: Sendable {
        let client: OAuthClient
        let redirectURI: String
        let state: String?
        let codeChallenge: String
    }

    enum Validation {
        case ok(AuthorizationRequest)
        /// The client or redirect URI cannot be trusted, so the error is shown here and never redirected.
        case page(String)
        case redirect(Response)
    }

    func validate(_ parameters: [String: String]) -> Validation {
        guard let client = OAuthClient.find(parameters["client_id"]) else {
            return .page("This sign-in link is not from a client Sugarbar knows.")
        }
        guard let redirectURI = parameters["redirect_uri"], client.allows(redirectURI: redirectURI) else {
            return .page("This sign-in link would send you somewhere Sugarbar does not allow.")
        }
        let state = parameters["state"]
        func fail(_ error: String, _ description: String) -> Validation {
            .redirect(redirect(to: redirectURI, ["error": error, "error_description": description, "state": state]))
        }
        guard parameters["response_type"] == "code" else { return fail("unsupported_response_type", "only code is supported") }
        guard let challenge = parameters["code_challenge"], parameters["code_challenge_method"] == "S256",
              challenge.count == 43, challenge.allSatisfy(Self.isBase64URL)
        else { return fail("invalid_request", "PKCE with S256 is required") }
        if let resource = parameters["resource"], !matchesResource(resource) {
            return fail("invalid_target", "unknown resource")
        }
        if let scope = parameters["scope"],
           !scope.split(separator: " ").allSatisfy({ $0 == Self.scope || $0 == "offline_access" }) {
            return fail("invalid_scope", "only the mcp scope is supported")
        }
        return .ok(AuthorizationRequest(client: client, redirectURI: redirectURI, state: state, codeChallenge: challenge))
    }

    func authorizePage(request: Request, context: AppContext) async throws -> Response {
        guard try await allowAuthorize(request: request, context: context) else {
            return page(.tooManyRequests, message: "Too many requests. Try again in a minute.")
        }
        let parameters = Dictionary(request.uri.queryParameters.map { (String($0.key), String($0.value)) }, uniquingKeysWith: { first, _ in first })
        switch validate(parameters) {
        case .page(let message): return page(.badRequest, message: message)
        case .redirect(let response): return response
        case .ok(let authorization): return loginPage(authorization, parameters: parameters)
        }
    }

    func authorizeSubmit(request: Request, context: AppContext) async throws -> Response {
        guard try await allowAuthorize(request: request, context: context) else {
            return page(.tooManyRequests, message: "Too many requests. Try again in a minute.")
        }
        let form = try await Self.form(request)
        let authorization: AuthorizationRequest
        switch validate(form) {
        case .page(let message): return page(.badRequest, message: message)
        case .redirect(let response): return response
        case .ok(let valid): authorization = valid
        }
        if form["decision"] == "deny" {
            return redirect(to: authorization.redirectURI, ["error": "access_denied", "state": authorization.state])
        }
        let account = String((form["account"] ?? "").prefix(100))
        let address = clients.key(request: request, context: context)
        let loginKey = address + "|" + account
        let backoff = RateLimits.LoginBackoff(
            freeFailures: configuration.limits.loginFreeFailures, base: configuration.limits.loginBackoff, maximum: configuration.limits.loginBackoffMaximum
        )
        guard try await limits.reserveLoginAttempt(loginKey, backoff: backoff, logger: context.logger),
              try await limits.allow("login:" + account, limit: configuration.limits.loginAttemptsPerAccount, per: configuration.limits.loginAttemptWindow, logger: context.logger)
        else {
            context.logger.warning("sign-in refused: too many failed attempts")
            return loginPage(authorization, parameters: form, error: "Too many failed sign-ins. Wait a while before trying again.", status: .tooManyRequests)
        }
        let stored = try await store.passwordHash(account: account, logger: context.logger)
        guard let accepted = await OwnerPassword.check(form["password"] ?? "", against: stored?.hash) else {
            context.logger.warning("sign-in refused: too many password checks waiting")
            return loginPage(authorization, parameters: form, error: "Sugarbar is busy. Try again in a moment.", status: .serviceUnavailable)
        }
        guard accepted, let stored else {
            context.logger.warning("sign-in failed")
            return loginPage(authorization, parameters: form, error: "Wrong account or password.", status: .unauthorized)
        }
        try await limits.clearLoginFailures(loginKey, logger: context.logger)
        context.account.id = stored.accountId
        let code = try await store.createCode(
            accountId: stored.accountId, clientId: authorization.client.id,
            redirectURI: authorization.redirectURI, codeChallenge: authorization.codeChallenge, logger: context.logger
        )
        return redirect(to: authorization.redirectURI, ["code": code, "state": authorization.state])
    }


    func token(request: Request, context: AppContext) async throws -> Response {
        let address = clients.key(request: request, context: context)
        guard try await limits.allow("token:" + address, limit: configuration.limits.tokenPerMinute, per: .seconds(60), logger: context.logger) else {
            var response = tokenError(.tooManyRequests, "slow_down", "too many token requests")
            response.headers[.retryAfter] = "\(RateLimits.secondsLeft(in: .seconds(60)))"
            return response
        }
        let form = try await Self.form(request)
        guard let client = OAuthClient.find(form["client_id"] ?? basicClientId(request)) else {
            return tokenError(.unauthorized, "invalid_client", "unknown client")
        }
        if let resource = form["resource"], !matchesResource(resource) {
            return tokenError(.badRequest, "invalid_target", "unknown resource")
        }
        switch form["grant_type"] {
        case "authorization_code":
            guard let code = form["code"], let verifier = form["code_verifier"], let redirectURI = form["redirect_uri"] else {
                return tokenError(.badRequest, "invalid_request", "code, code_verifier and redirect_uri are required")
            }
            let exchange = OAuthStore.CodeExchange(code: code, clientId: client.id, redirectURI: redirectURI, verifier: verifier)
            guard let issued = try await store.exchange(exchange, logger: context.logger) else {
                return tokenError(.badRequest, "invalid_grant", "the code is invalid, expired or does not match")
            }
            context.account.id = issued.accountId
            return tokens(issued.tokens)
        case "refresh_token":
            guard let refreshToken = form["refresh_token"] else {
                return tokenError(.badRequest, "invalid_request", "refresh_token is required")
            }
            switch try await store.refresh(refreshToken, clientId: client.id, logger: context.logger) {
            case .rotated(let issued): return tokens(issued)
            case .invalid: return tokenError(.badRequest, "invalid_grant", "the refresh token is invalid or expired")
            }
        default:
            return tokenError(.badRequest, "unsupported_grant_type", "only authorization_code and refresh_token")
        }
    }

    private func allowAuthorize(request: Request, context: AppContext) async throws -> Bool {
        try await limits.allow(
            "authorize:" + clients.key(request: request, context: context),
            limit: configuration.limits.authorizePerMinute, per: .seconds(60), logger: context.logger
        )
    }

    static func verifies(verifier: String, challenge: String) -> Bool {
        guard (43...128).contains(verifier.count),
              verifier.allSatisfy({ isBase64URL($0) || $0 == "." || $0 == "~" })
        else { return false }
        let digest = Data(SHA256.hash(data: Data(verifier.utf8)))
        return constantTimeEqual(Data(base64URL(digest).utf8), Data(challenge.utf8))
    }


    func matchesResource(_ resource: String) -> Bool {
        var trimmed = resource
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.lowercased() == configuration.resource.lowercased()
    }

    private func basicClientId(_ request: Request) -> String? {
        guard let header = request.headers[.authorization], header.lowercased().hasPrefix("basic "),
              let decoded = Data(base64Encoded: String(header.dropFirst(6))).flatMap({ String(data: $0, encoding: .utf8) }),
              let user = decoded.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first
        else { return nil }
        return String(user).removingPercentEncoding
    }

    private func tokens(_ issued: OAuthStore.Tokens) -> Response {
        var response = json(.ok, [
            "access_token": .string(issued.accessToken),
            "token_type": .string("Bearer"),
            "expires_in": .int(Int64(configuration.accessTokenLifetime)),
            "refresh_token": .string(issued.refreshToken),
            "scope": .string(Self.scope),
        ])
        response.headers[.cacheControl] = "no-store"
        return response
    }

    private func tokenError(_ status: HTTPResponse.Status, _ error: String, _ description: String) -> Response {
        var response = json(status, ["error": .string(error), "error_description": .string(description)])
        response.headers[.cacheControl] = "no-store"
        return response
    }

    private func redirect(to uri: String, _ parameters: [String: String?]) -> Response {
        var components = URLComponents(string: uri)!
        var items = components.queryItems ?? []
        for (name, value) in parameters.sorted(by: { $0.key < $1.key }) {
            if let value { items.append(URLQueryItem(name: name, value: value)) }
        }
        items.append(URLQueryItem(name: "iss", value: configuration.issuer))
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return Response(status: .found, headers: [.location: components.string!, .cacheControl: "no-store"])
    }

    private func json(_ status: HTTPResponse.Status, _ fields: [String: JSONValue]) -> Response {
        let data = (try? JSONEncoder().encode(JSONValue.object(fields))) ?? Data()
        return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    static func form(_ request: Request) async throws -> [String: String] {
        let body = try await request.body.collect(upTo: formLimit)
        var fields: [String: String] = [:]
        for pair in String(buffer: body).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let decode = { (raw: Substring) in String(raw).replacingOccurrences(of: "+", with: " ").removingPercentEncoding }
            guard let name = decode(parts[0]), let value = decode(parts.count > 1 ? parts[1] : "") else { continue }
            if fields[name] == nil { fields[name] = value }
        }
        return fields
    }

    static func isBase64URL(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }


    private static let forwarded = ["client_id", "redirect_uri", "response_type", "state", "code_challenge", "code_challenge_method", "resource", "scope"]

    private func loginPage(_ authorization: AuthorizationRequest, parameters: [String: String], error: String? = nil, status: HTTPResponse.Status = .ok) -> Response {
        let hidden = Self.forwarded.compactMap { name in
            parameters[name].map { #"<input type="hidden" name="\#(name)" value="\#(html($0))">"# }
        }.joined(separator: "\n")
        let destination = URLComponents(string: authorization.redirectURI)?.host ?? authorization.redirectURI
        let body = """
            <h1>Sign in to Sugarbar</h1>
            <p><strong>\(html(authorization.client.name))</strong> (\(html(URLComponents(string: authorization.client.id)?.host ?? ""))) wants to read your diabetes data and log Meals and Doses. You will be sent back to <strong>\(html(destination))</strong>.</p>
            \(error.map { #"<p class="error" role="alert">\#(html($0))</p>"# } ?? "")
            <form method="post" action="/oauth/authorize">
            \(hidden)
            <label>Account <input name="account" autocomplete="username" autocapitalize="none" required value="\(html(parameters["account"] ?? ""))"></label>
            <label>Password <input name="password" type="password" autocomplete="current-password" required></label>
            <div class="buttons"><button name="decision" value="allow">Allow</button><button name="decision" value="deny" formnovalidate class="secondary">Deny</button></div>
            </form>
            """
        return htmlResponse(status, body)
    }

    private func page(_ status: HTTPResponse.Status, message: String) -> Response {
        htmlResponse(status, "<h1>Sugarbar</h1><p class=\"error\">\(html(message))</p>")
    }

    private func htmlResponse(_ status: HTTPResponse.Status, _ body: String) -> Response {
        let document = """
            <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Sugarbar sign-in</title><style>
            body{font:16px -apple-system,system-ui,sans-serif;max-width:26rem;margin:3rem auto;padding:0 1rem;color:#222;background:#fff}
            @media (prefers-color-scheme:dark){body{color:#eee;background:#111}input{background:#222;color:#eee}}
            label{display:block;margin:1rem 0}input{display:block;width:100%;box-sizing:border-box;padding:.6rem;font-size:1rem;margin-top:.3rem}
            .buttons{display:flex;gap:.5rem}button{padding:.6rem 1.2rem;font-size:1rem}.secondary{background:none}.error{color:#c0392b}
            </style></head><body>\(body)</body></html>
            """
        return Response(
            status: status,
            headers: [
                .contentType: "text/html; charset=utf-8",
                .cacheControl: "no-store",
                .contentSecurityPolicy: "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'",
                HTTPField.Name("X-Frame-Options")!: "DENY",
                HTTPField.Name("Referrer-Policy")!: "no-referrer",
            ],
            body: .init(byteBuffer: ByteBuffer(string: document))
        )
    }

    private func html(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
