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

/// Browsers send `Origin`; MCP clients on the Mac do not. Refusing it shuts out DNS-rebinding
/// pages, as the transport spec requires, and a 401 carries the `WWW-Authenticate` challenge
/// MCP clients look for.
struct MCPGuardMiddleware: RouterMiddleware {
    func handle(_ request: Request, context: AppContext, next: (Request, AppContext) async throws -> Response) async throws -> Response {
        if request.headers[.origin] != nil {
            throw APIError(.forbidden, "requests from browsers are not accepted")
        }
        do {
            return try await next(request, context)
        } catch let error as APIError where error.status == .unauthorized {
            var response = try error.response(from: request, context: context)
            response.headers[.wwwAuthenticate] = "Bearer realm=\"sugarbar\""
            return response
        }
    }
}

extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}
