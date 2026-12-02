import AsyncHTTPClient
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOHTTP1
import SugarbarCore

/// `SugarbarCore`'s transport over AsyncHTTPClient, since URLSession is not usable on the server.
struct AsyncHTTPTransport: HTTPTransport {
    let http: HTTPClient
    var timeout: TimeAmount = .seconds(20)

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        guard let url = request.url else { throw URLError(.badURL) }
        var outgoing = HTTPClientRequest(url: url.absoluteString)
        outgoing.method = HTTPMethod(rawValue: request.httpMethod ?? "GET")
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            outgoing.headers.add(name: name, value: value)
        }
        if let body = request.httpBody { outgoing.body = .bytes(ByteBuffer(bytes: body)) }
        let response = try await http.execute(outgoing, timeout: timeout)
        let body = try await response.body.collect(upTo: 4 << 20)
        return HTTPResponse(status: Int(response.status.code), body: Data(buffer: body), url: url)
    }
}

/// Where the server gets the latest CGM graph for an account.
protocol GlucoseSource: Sendable {
    func graph(for credentials: LibreCredentials) async throws -> GraphSnapshot
}

/// One `LibreLinkUpClient` per login, so its session token (kept in memory only) is reused across runs.
actor LibreLinkUpSource: GlucoseSource {
    private let transport: HTTPTransport
    private var clients: [String: LibreLinkUpClient] = [:]

    init(transport: HTTPTransport) {
        self.transport = transport
    }

    func graph(for credentials: LibreCredentials) async throws -> GraphSnapshot {
        try await client(for: credentials.email).fetchGraph(
            email: credentials.email,
            password: credentials.password,
            preferredPatientId: credentials.patientId
        )
    }

    private func client(for email: String) -> LibreLinkUpClient {
        if let client = clients[email] { return client }
        let client = LibreLinkUpClient(transport: transport) { userId in
            SHA256.hash(data: Data(userId.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        clients[email] = client
        return client
    }
}
