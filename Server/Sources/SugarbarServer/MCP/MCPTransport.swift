import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import PostgresNIO

/// MCP over Streamable HTTP, without the optional SSE stream: each POST carries one JSON-RPC
/// message and a request is answered with one `application/json` response. Stateless, so no
/// `Mcp-Session-Id`.
enum MCPTransport {
    static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static let protocolVersionHeader = HTTPField.Name("MCP-Protocol-Version")!

    static func post(request: Request, context: AppContext, db: PostgresClient) async throws -> Response {
        let accountId = try context.accountId
        if let version = request.headers[protocolVersionHeader], !supportedVersions.contains(version) {
            throw APIError.badRequest("unsupported MCP-Protocol-Version \(version)")
        }
        let body = try await request.body.collect(upTo: context.maxUploadSize)
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(String(buffer: body).utf8)) else {
            return json(.badRequest, reply(id: .null, error: RPCError(code: -32700, message: "Parse error")))
        }
        guard case .object(let fields) = message else {
            return json(.badRequest, reply(id: .null, error: RPCError(code: -32600, message: "Expected one JSON-RPC message; batches are not supported")))
        }
        guard let method = fields["method"]?.stringValue else { return Response(status: .accepted) }
        guard let id = fields["id"] else { return Response(status: .accepted) }

        let server = MCPServer(data: AccountData(db: db, accountId: accountId, logger: context.logger))
        do {
            let result = try await server.handle(method: method, params: fields["params"]?.objectValue ?? [:])
            return json(.ok, reply(id: id, result: result))
        } catch let error as RPCError {
            return json(.ok, reply(id: id, error: error))
        }
    }

    static func reply(id: JSONValue, result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    static func reply(id: JSONValue, error: RPCError) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .int(Int64(error.code)), "message": .string(error.message)])])
    }

    static func json(_ status: HTTPResponse.Status, _ value: JSONValue) -> Response {
        let data = (try? JSONEncoder().encode(value)) ?? Data()
        return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}

struct RPCError: Error {
    let code: Int
    let message: String
}

/// Guards `/mcp`. Without `PUBLIC_URL` (a server on the Mac) it takes the account tokens and
/// refuses every request with an `Origin` (DNS rebinding, as the transport spec requires). On a
/// public URL it takes OAuth access tokens only, unless account tokens are allowed explicitly,
/// lets Claude's origins through, and the 401 challenge points at the protected resource
/// metadata where Claude starts its sign-in. Requests are counted per token and only once the
/// token is known to be good, so nobody without one can use up the owner's allowance; a request
/// without a token is turned away before the database is asked anything.
struct MCPGuardMiddleware: RouterMiddleware {
    let db: PostgresClient
    let oauth: OAuthStore?
    let limits: RateLimits

    static let allowedOrigins: Set<String> = ["https://claude.ai", "https://claude.com"]

    func handle(_ request: Request, context: AppContext, next: (Request, AppContext) async throws -> Response) async throws -> Response {
        if let origin = request.headers[.origin], !allows(origin: origin) {
            context.logger.warning("mcp request refused by origin", metadata: ["origin": "\(origin.prefix(100))"])
            throw APIError(.forbidden, "requests from browsers are not accepted")
        }
        guard let token = bearerToken(request) else { return try challenge(request: request, context: context, error: nil) }
        if let oauth, let accountId = try await oauth.account(forAccessToken: token, logger: context.logger) {
            context.account.id = accountId
        } else if oauth?.configuration.allowAccountTokens ?? true, let accountId = try await staticTokenAccount(token, logger: context.logger) {
            context.account.id = accountId
        } else {
            return try challenge(request: request, context: context, error: "invalid_token")
        }
        guard try await limits.allow("mcp:" + Tokens.hash(token), limit: requestsPerMinute, per: .seconds(60), logger: context.logger) else {
            var response = try APIError(.tooManyRequests, "too many requests").response(from: request, context: context)
            response.headers[.retryAfter] = "\(RateLimits.secondsLeft(in: .seconds(60)))"
            return response
        }
        return try await next(request, context)
    }

    private var requestsPerMinute: Int {
        (oauth?.configuration.limits ?? OAuthConfiguration.Limits()).mcpPerMinute
    }

    private func allows(origin: String) -> Bool {
        guard let oauth else { return false }
        return Self.allowedOrigins.contains(origin) || origin == oauth.configuration.publicURL
    }

    private func bearerToken(_ request: Request) -> String? {
        guard let header = request.headers[.authorization], header.lowercased().hasPrefix("bearer ") else { return nil }
        let token = header.dropFirst("bearer ".count).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    private func staticTokenAccount(_ token: String, logger: Logger) async throws -> Int64? {
        for try await id in try await db.query("SELECT account_id FROM tokens WHERE token_hash = \(Tokens.hash(token))", logger: logger).decode(Int64.self) {
            return id
        }
        return nil
    }

    private func challenge(request: Request, context: AppContext, error: String?) throws -> Response {
        var response = try APIError.unauthorized.response(from: request, context: context)
        var parameters = ["realm=\"sugarbar\""]
        if let oauth {
            parameters.append("resource_metadata=\"\(oauth.configuration.resourceMetadataURL)\"")
            parameters.append("scope=\"\(OAuthRoutes.scope)\"")
        }
        if let error { parameters.append("error=\"\(error)\"") }
        response.headers[.wwwAuthenticate] = "Bearer " + parameters.joined(separator: ", ")
        return response
    }
}

extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

/// The platform terminates TLS, so the header is only sent when the server knows it is behind HTTPS.
struct StrictTransportMiddleware: RouterMiddleware {
    static let header = HTTPField.Name("Strict-Transport-Security")!

    func handle(_ request: Request, context: AppContext, next: (Request, AppContext) async throws -> Response) async throws -> Response {
        var response = try await next(request, context)
        response.headers[Self.header] = "max-age=31536000"
        return response
    }
}
