import Crypto
import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import Testing
@testable import SugarbarServer

private let publicURL = "https://sugarbar.example"
private let claudeAI = "https://claude.ai/oauth/mcp-oauth-client-metadata"
private let callback = "https://claude.ai/api/mcp/auth_callback"
private let password = "correct horse battery staple"

@Suite struct OAuthTests {
    @Test func metadataAndChallengePointClaudeAtTheSignIn() async throws {
        try await withServer(oauth: try hosted()) { client in
            let resource = try await client.json("/.well-known/oauth-protected-resource/mcp")
            #expect(resource["resource"] == .string("\(publicURL)/mcp"))
            #expect(resource["authorization_servers"] == .array([.string(publicURL)]))
            let server = try await client.json("/.well-known/oauth-authorization-server")
            #expect(server["issuer"] == .string(publicURL))
            #expect(server["code_challenge_methods_supported"] == .array([.string("S256")]))
            #expect(server["client_id_metadata_document_supported"] == .bool(true))

            let anonymous = try await client.mcpPing(token: nil)
            #expect(anonymous.status == .unauthorized)
            #expect(anonymous.headers[.wwwAuthenticate]?.contains(#"resource_metadata="\#(publicURL)/.well-known/oauth-protected-resource/mcp""#) == true)
        }
    }

    @Test func signInWithPKCEGivesATokenForMCPOnly() async throws {
        let (name, staticToken) = try await accountWithPassword()
        try await withServer(oauth: try hosted()) { client in
            let verifier = randomVerifier()
            let page = try await client.execute(uri: "/oauth/authorize?" + query(authorizeParameters(verifier: verifier)), method: .get)
            #expect(page.status == .ok)
            #expect(String(buffer: page.body).contains("Claude"))

            let wrong = try await client.signIn(account: name, password: "nope", verifier: verifier)
            #expect(wrong.status == .unauthorized && wrong.headers[.location] == nil)

            let stolen = try await client.code(account: name, verifier: verifier)
            let mismatch = try await client.exchange(code: stolen, verifier: randomVerifier())
            #expect(mismatch.status == .badRequest && String(buffer: mismatch.body).contains("invalid_grant"))
            #expect(try await client.exchange(code: stolen, verifier: verifier).status == .badRequest)

            let code = try await client.code(account: name, verifier: verifier)
            let tokens = try await client.tokens(try await client.exchange(code: code, verifier: verifier))
            let ping = try await client.mcpPing(token: tokens.access, origin: "https://claude.ai")
            #expect(ping.status == .ok && ping.headers[StrictTransportMiddleware.header] != nil)
            #expect(try await client.mcpPing(token: tokens.access, origin: "https://evil.example").status == .forbidden)
            #expect(try await client.send(.get, "/v1/readings", token: tokens.access).status == .unauthorized)

            #expect(try await client.mcpPing(token: staticToken).status == .unauthorized)
        }
        var allowing = try hosted()
        allowing.allowAccountTokens = true
        try await withServer(oauth: allowing) { client in
            let ping = try await client.mcpPing(token: staticToken)
            #expect(ping.status == .ok)
        }
        try await withServer { client in
            let ping = try await client.mcpPing(token: staticToken)
            #expect(ping.status == .ok)
        }
    }

    @Test func badRedirectIsShownNotFollowedAndPlainPKCEIsRefused() async throws {
        try await withServer(oauth: try hosted()) { client in
            var parameters = authorizeParameters(verifier: randomVerifier())
            parameters["redirect_uri"] = "https://evil.example/callback"
            let evil = try await client.execute(uri: "/oauth/authorize?" + query(parameters), method: .get)
            #expect(evil.status == .badRequest && evil.headers[.location] == nil)

            parameters = authorizeParameters(verifier: randomVerifier())
            parameters["code_challenge_method"] = "plain"
            let plain = try await client.execute(uri: "/oauth/authorize?" + query(parameters), method: .get)
            #expect(plain.status == .found)
            #expect(plain.headers[.location]?.hasPrefix("\(callback)?error=invalid_request") == true)
            #expect(plain.headers[.location]?.contains("state=xyz") == true)
        }
    }

    @Test func expiredAccessTokenIsRefreshedAndARefreshTokenWorksOnce() async throws {
        let (name, _) = try await accountWithPassword()
        var configuration = try hosted()
        configuration.refreshGraceWindow = 0
        try await withServer(oauth: configuration) { client in
            let verifier = randomVerifier()
            let first = try await client.tokens(try await client.exchange(code: try await client.code(account: name, verifier: verifier), verifier: verifier))
            try await sql { db in try await db.query("UPDATE oauth_tokens SET expires_at = now() - interval '1 second' WHERE token_hash = \(Tokens.hash(first.access))") }
            let expired = try await client.mcpPing(token: first.access)
            #expect(expired.status == .unauthorized && expired.headers[.wwwAuthenticate]?.contains("invalid_token") == true)

            let second = try await client.tokens(try await client.refresh(first.refresh))
            #expect(second.refresh != first.refresh)
            #expect(try await client.mcpPing(token: second.access).status == .ok)

            #expect(try await client.refresh(first.refresh).status == .badRequest)
            #expect(try await client.mcpPing(token: second.access).status == .unauthorized)
            #expect(try await client.refresh(second.refresh).status == .badRequest)
        }
    }

    @Test func revokeOAuthSignsOutEveryConnector() async throws {
        let (name, _) = try await accountWithPassword()
        try await withServer(oauth: try hosted()) { client in
            let verifier = randomVerifier()
            let tokens = try await client.tokens(try await client.exchange(code: try await client.code(account: name, verifier: verifier), verifier: verifier))
            _ = try await AdminCommand.revokeOAuth(account: name).run(ServerConfiguration(databaseURL: testDatabaseURL), logger: testLogger)
            #expect(try await client.mcpPing(token: tokens.access).status == .unauthorized)
            #expect(try await client.refresh(tokens.refresh).status == .badRequest)
        }
    }

    @Test func refreshRetriedRightAwayGetsTheSamePairUntilTheNewTokenIsUsed() async throws {
        let (name, _) = try await accountWithPassword()
        try await withServer(oauth: try hosted()) { client in
            let verifier = randomVerifier()
            let first = try await client.tokens(try await client.exchange(code: try await client.code(account: name, verifier: verifier), verifier: verifier))
            let second = try await client.tokens(try await client.refresh(first.refresh))
            let retried = try await client.tokens(try await client.refresh(first.refresh))
            #expect(retried.access == second.access && retried.refresh == second.refresh)
            #expect(try await client.mcpPing(token: second.access).status == .ok)

            let third = try await client.tokens(try await client.refresh(second.refresh))
            #expect(try await client.refresh(first.refresh).status == .badRequest)
            #expect(try await client.mcpPing(token: third.access).status == .unauthorized)
        }
    }

    @Test func replayedCodeRevokesTheTokensItGave() async throws {
        let (name, _) = try await accountWithPassword()
        try await withServer(oauth: try hosted()) { client in
            let verifier = randomVerifier()
            let code = try await client.code(account: name, verifier: verifier)
            let tokens = try await client.tokens(try await client.exchange(code: code, verifier: verifier))
            #expect(try await client.mcpPing(token: tokens.access).status == .ok)

            #expect(try await client.exchange(code: code, verifier: verifier).status == .badRequest)
            #expect(try await client.mcpPing(token: tokens.access).status == .unauthorized)
            #expect(try await client.refresh(tokens.refresh).status == .badRequest)
        }
    }

    @Test func codeIsBoundToItsLifetimeClientAndRedirect() async throws {
        let (name, _) = try await accountWithPassword()
        try await withServer(oauth: try hosted()) { client in
            let verifier = randomVerifier()
            func exchange(_ code: String, _ changes: [String: String] = [:]) async throws -> TestResponse {
                let fields = ["grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": callback, "client_id": claudeAI]
                return try await client.form("/oauth/token", fields.merging(changes) { $1 })
            }

            let expired = try await client.code(account: name, verifier: verifier)
            try await sql { db in try await db.query("UPDATE oauth_codes SET expires_at = now() - interval '1 second' WHERE code_hash = \(Tokens.hash(expired))") }
            let wrongClient = try await client.code(account: name, verifier: verifier)
            let wrongRedirect = try await client.code(account: name, verifier: verifier)
            for response in [
                try await exchange(expired),
                try await exchange(wrongClient, ["client_id": "https://claude.ai/oauth/claude-code-client-metadata"]),
                try await exchange(wrongRedirect, ["redirect_uri": callback + "/"]),
                try await exchange(wrongRedirect),
            ] {
                #expect(response.status == .badRequest && String(buffer: response.body).contains("invalid_grant"))
            }
            #expect(try await exchange(try await client.code(account: name, verifier: verifier), ["client_id": "https://evil.example/client"]).status == .unauthorized)
        }
    }

    @Test func loopbackRedirectsAreForClaudeCodeOnlyAndOnlyTheCallbackPath() {
        let claudeCode = OAuthClient.find("https://claude.ai/oauth/claude-code-client-metadata")!
        #expect(claudeCode.allows(redirectURI: "http://localhost:53124/callback"))
        #expect(claudeCode.allows(redirectURI: "http://127.0.0.1:8/callback?x=1"))
        for refused in [
            "https://localhost:53124/callback", "http://localhost:53124/callback/more", "http://localhost:53124/",
            "http://localhost.evil.example/callback", "http://user@localhost:53124/callback", "http://localhost:53124/callback#fragment",
            "http://[::1]:53124/callback", "http://192.168.1.10:53124/callback",
        ] {
            #expect(!claudeCode.allows(redirectURI: refused), "\(refused)")
        }
        #expect(!OAuthClient.find(claudeAI)!.allows(redirectURI: "http://localhost:53124/callback"))
    }

    @Test func failedSignInsLockOneAddressOutOnEveryInstanceAndNobodyElse() async throws {
        let (name, _) = try await accountWithPassword()
        var configuration = try hosted()
        configuration.limits.loginFreeFailures = 3
        let attacker = randomAddress(), owner = randomAddress()
        try await withServer(oauth: configuration, trustedProxyHops: 1) { client in
            let burst = try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                for _ in 0..<6 {
                    group.addTask { try await client.signIn(account: name, password: "guess", verifier: randomVerifier(), forwardedFor: attacker).status }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(burst.filter { $0 == .unauthorized }.count == 3)
            #expect(burst.filter { $0 == .tooManyRequests }.count == 3)
        }
        try await withServer(oauth: configuration, trustedProxyHops: 1) { client in
            let locked = try await client.signIn(account: name, password: password, verifier: randomVerifier(), forwardedFor: attacker)
            #expect(locked.status == .tooManyRequests)
            let spoofed = try await client.signIn(account: name, password: password, verifier: randomVerifier(), forwardedFor: "\(owner), \(attacker)")
            #expect(spoofed.status == .tooManyRequests)
            let elsewhere = try await client.signIn(account: name, password: password, verifier: randomVerifier(), forwardedFor: "\(attacker), \(owner)")
            #expect(elsewhere.status == .found)
        }
    }

    @Test func aSuccessfulSignInForgetsEarlierFailures() async throws {
        let (name, _) = try await accountWithPassword()
        var configuration = try hosted()
        configuration.limits.loginFreeFailures = 2
        try await withServer(oauth: configuration) { client in
            for _ in 0..<3 {
                let wrong = try await client.signIn(account: name, password: "guess", verifier: randomVerifier())
                let right = try await client.signIn(account: name, password: password, verifier: randomVerifier())
                #expect(wrong.status == .unauthorized && right.status == .found)
            }
        }
    }

    @Test func tokenEndpointIsLimitedPerAddressAndMCPPerValidToken() async throws {
        let (name, _) = try await accountWithPassword()
        var configuration = try hosted()
        configuration.limits.tokenPerMinute = 2
        configuration.limits.mcpPerMinute = 2
        let noisy = randomAddress()
        try await withServer(oauth: configuration, trustedProxyHops: 1) { client in
            let verifier = randomVerifier()
            let code = try await client.code(account: name, verifier: verifier)
            for _ in 0..<2 {
                let junk = try await client.form("/oauth/token", ["grant_type": "refresh_token", "refresh_token": "sbr_junk", "client_id": claudeAI], forwardedFor: noisy)
                #expect(junk.status == .badRequest)
            }
            let limited = try await client.form("/oauth/token", ["grant_type": "refresh_token", "refresh_token": "sbr_junk", "client_id": claudeAI], forwardedFor: noisy)
            #expect(limited.status == .tooManyRequests && limited.headers[.retryAfter] != nil)

            let tokens = try await client.tokens(try await client.exchange(code: code, verifier: verifier, forwardedFor: randomAddress()))
            for _ in 0..<5 {
                let junk = try await client.mcpPing(token: "sba_junk")
                let anonymous = try await client.mcpPing(token: nil)
                #expect(junk.status == .unauthorized && anonymous.status == .unauthorized)
            }
            #expect(try await client.mcpPing(token: tokens.access).status == .ok)
            #expect(try await client.mcpPing(token: tokens.access).status == .ok)
            #expect(try await client.mcpPing(token: tokens.access).status == .tooManyRequests)
        }
    }

    @Test func cloudRunNeedsAPublicURLAndTrustsOnlyItsOwnForwardedHop() throws {
        let database = ["DATABASE_URL": "postgres://sugarbar@localhost/sugarbar"]
        #expect(throws: ConfigurationError.self) { try ServerConfiguration.fromEnvironment(database.merging(["K_SERVICE": "sugarbar"]) { $1 }) }
        let hosted = try ServerConfiguration.fromEnvironment(database.merging(["K_SERVICE": "sugarbar", "PUBLIC_URL": publicURL]) { $1 })
        #expect(hosted.trustedProxyHops == 1)
        #expect(try ServerConfiguration.fromEnvironment(database).trustedProxyHops == 0)

        let header = ["198.51.100.1, 203.0.113.5", "192.0.2.77"]
        #expect(ClientAddress.resolve(forwardedFor: header, peer: "10.0.0.1", trustedProxyHops: 1) == "192.0.2.77")
        #expect(ClientAddress.resolve(forwardedFor: header, peer: "10.0.0.1", trustedProxyHops: 2) == "203.0.113.5")
        #expect(ClientAddress.resolve(forwardedFor: header, peer: "10.0.0.1", trustedProxyHops: 0) == "10.0.0.1")
        #expect(ClientAddress.resolve(forwardedFor: [], peer: nil, trustedProxyHops: 1) == "unknown")
        #expect(ClientAddress.bucket("2001:db8:1:2:aaaa::1") == ClientAddress.bucket("2001:db8:1:2:bbbb::2"))
        #expect(ClientAddress.bucket("2001:db8:1:2::1") != ClientAddress.bucket("2001:db8:1:3::1"))
    }
}

/// Limits shared through the test database would trip across tests and reruns; the tests of a limit set their own.
private func hosted() throws -> OAuthConfiguration {
    var configuration = try OAuthConfiguration(publicURL: publicURL)
    configuration.limits.loginAttemptsPerAccount = .max
    configuration.limits.authorizePerMinute = .max
    configuration.limits.tokenPerMinute = .max
    configuration.limits.mcpPerMinute = .max
    return configuration
}

private struct IssuedTokens { let access: String; let refresh: String }

private func accountWithPassword() async throws -> (name: String, token: String) {
    let name = "test-\(UUID().uuidString)"
    let configuration = ServerConfiguration(databaseURL: testDatabaseURL)
    let output = try await AdminCommand.createAccount(name: name).run(configuration, logger: testLogger)
    _ = try await AdminCommand.setOwnerPassword(account: name, password: password).run(configuration, logger: testLogger)
    return (name, String(output.split(separator: "\n").last!))
}

private func sql(_ body: @Sendable (PostgresClient) async throws -> Void) async throws {
    let db = PostgresClient(configuration: try postgresConfiguration(url: testDatabaseURL), backgroundLogger: testLogger)
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { await db.run() }
        defer { group.cancelAll() }
        try await body(db)
    }
}

private func randomAddress() -> String {
    "10.\(Int.random(in: 0...255)).\(Int.random(in: 0...255)).\(Int.random(in: 1...254))"
}

private func randomVerifier() -> String {
    OAuthRoutes.base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
}

private func authorizeParameters(verifier: String) -> [String: String] {
    [
        "response_type": "code", "client_id": claudeAI, "redirect_uri": callback, "state": "xyz", "scope": "mcp",
        "code_challenge": OAuthRoutes.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))),
        "code_challenge_method": "S256", "resource": "\(publicURL)/mcp",
    ]
}

private func query(_ parameters: [String: String]) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return parameters.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)" }.joined(separator: "&")
}

private extension TestClientProtocol {
    func json(_ uri: String) async throws -> [String: SugarbarServer.JSONValue] {
        let response = try await execute(uri: uri, method: .get)
        return try JSONDecoder().decode(SugarbarServer.JSONValue.self, from: response.body).objectValue ?? [:]
    }

    func mcpPing(token: String?, origin: String? = nil) async throws -> TestResponse {
        var headers: HTTPFields = [.contentType: "application/json"]
        if let token { headers[.authorization] = "Bearer \(token)" }
        if let origin { headers[.origin] = origin }
        return try await execute(uri: "/mcp", method: .post, headers: headers, body: ByteBuffer(string: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
    }

    func form(_ uri: String, _ fields: [String: String], forwardedFor: String? = nil) async throws -> TestResponse {
        var headers: HTTPFields = [.contentType: "application/x-www-form-urlencoded"]
        if let forwardedFor { headers[ClientAddress.forwardedFor] = forwardedFor }
        return try await execute(uri: uri, method: .post, headers: headers, body: ByteBuffer(string: query(fields)))
    }

    func signIn(account: String, password: String, verifier: String, forwardedFor: String? = nil) async throws -> TestResponse {
        var fields = authorizeParameters(verifier: verifier)
        fields["account"] = account
        fields["password"] = password
        fields["decision"] = "allow"
        return try await form("/oauth/authorize", fields, forwardedFor: forwardedFor)
    }

    func code(account: String, verifier: String) async throws -> String {
        let response = try await signIn(account: account, password: password, verifier: verifier)
        let location = try #require(response.headers[.location])
        let items = URLComponents(string: location)?.queryItems ?? []
        #expect(location.hasPrefix(callback + "?"))
        #expect(items.first { $0.name == "state" }?.value == "xyz")
        #expect(items.first { $0.name == "iss" }?.value == publicURL)
        return try #require(items.first { $0.name == "code" }?.value)
    }

    func exchange(code: String, verifier: String, forwardedFor: String? = nil) async throws -> TestResponse {
        try await form("/oauth/token", [
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier,
            "redirect_uri": callback, "client_id": claudeAI, "resource": "\(publicURL)/mcp",
        ], forwardedFor: forwardedFor)
    }

    func refresh(_ token: String) async throws -> TestResponse {
        try await form("/oauth/token", ["grant_type": "refresh_token", "refresh_token": token, "client_id": claudeAI])
    }

    func tokens(_ response: TestResponse) async throws -> IssuedTokens {
        guard response.status == .ok else { throw UnexpectedStatus(status: response.status, body: String(buffer: response.body)) }
        let fields = try JSONDecoder().decode(SugarbarServer.JSONValue.self, from: response.body).objectValue ?? [:]
        #expect(fields["token_type"] == .string("Bearer") && fields["expires_in"] == .int(3600))
        return IssuedTokens(access: try #require(fields["access_token"]?.stringValue), refresh: try #require(fields["refresh_token"]?.stringValue))
    }
}
