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
            #expect(try await client.mcpPing(token: tokens.access).status == .ok)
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
        try await withServer(oauth: try hosted()) { client in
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

    @Test func failedSignInsLockTheLoginOnEveryInstance() async throws {
        let (name, _) = try await accountWithPassword()
        var configuration = try hosted()
        configuration.limits.loginFailuresPerAccount = 3
        try await withServer(oauth: configuration) { client in
            let verifier = randomVerifier()
            for _ in 0..<3 {
                let failed = try await client.signIn(account: name, password: "guess", verifier: verifier)
                #expect(failed.status == .unauthorized)
            }
        }
        try await withServer(oauth: configuration) { client in
            let locked = try await client.signIn(account: name, password: password, verifier: randomVerifier())
            #expect(locked.status == .tooManyRequests)
        }
    }
}

/// Limits shared through the test database would trip across tests and reruns; the lockout test sets its own.
private func hosted() throws -> OAuthConfiguration {
    var configuration = try OAuthConfiguration(publicURL: publicURL)
    configuration.limits.loginFailuresTotal = .max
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

    func mcpPing(token: String?) async throws -> TestResponse {
        var headers: HTTPFields = [.contentType: "application/json"]
        if let token { headers[.authorization] = "Bearer \(token)" }
        return try await execute(uri: "/mcp", method: .post, headers: headers, body: ByteBuffer(string: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
    }

    func form(_ uri: String, _ fields: [String: String]) async throws -> TestResponse {
        try await execute(uri: uri, method: .post, headers: [.contentType: "application/x-www-form-urlencoded"], body: ByteBuffer(string: query(fields)))
    }

    func signIn(account: String, password: String, verifier: String) async throws -> TestResponse {
        var fields = authorizeParameters(verifier: verifier)
        fields["account"] = account
        fields["password"] = password
        fields["decision"] = "allow"
        return try await form("/oauth/authorize", fields)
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

    func exchange(code: String, verifier: String) async throws -> TestResponse {
        try await form("/oauth/token", [
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier,
            "redirect_uri": callback, "client_id": claudeAI, "resource": "\(publicURL)/mcp",
        ])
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
