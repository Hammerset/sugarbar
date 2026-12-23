import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import SugarbarCore
import Testing
@testable import SugarbarServer

private typealias JSONValue = SugarbarServer.JSONValue

/// Stands in for Anthropic: keeps what it was sent and answers what the test says. No test calls the real API.
private actor FakeAnthropic {
    var status = 200
    var stopReason = "end_turn"
    var text: String
    private(set) var requests: [(headers: [String: String], body: JSONValue)] = []

    init(text: String = #"{"summary":"The default stands.","insulin_effect":null,"meals":[]}"#) { self.text = text }

    func set(status: Int = 200, stopReason: String = "end_turn") {
        self.status = status
        self.stopReason = stopReason
    }

    func answer(headers: [String: String], body: JSONValue) throws -> (Int, Data) {
        requests.append((headers, body))
        let content: JSONValue = .array([
            .object(["type": .string("thinking"), "thinking": .string(""), "signature": .string("x")]),
            .object(["type": .string("text"), "text": .string(text)]),
        ])
        return (status, try JSONEncoder().encode(JSONValue.object([
            "model": .string("claude-sonnet-5-6"), "content": content, "stop_reason": .string(stopReason),
            "usage": .object(["input_tokens": .int(10), "output_tokens": .int(20)]),
        ])))
    }
}

private struct FakeTransport: HTTPTransport {
    let fake: FakeAnthropic
    func send(_ request: URLRequest) async throws -> SugarbarCore.HTTPResponse {
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        let (status, body) = try await fake.answer(
            headers: request.allHTTPHeaderFields ?? [:], body: try JSONDecoder().decode(JSONValue.self, from: request.httpBody ?? Data())
        )
        return .init(status: status, body: body, url: request.url!)
    }
}

private struct FailingTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> SugarbarCore.HTTPResponse { throw URLError(.timedOut) }
}

private let question = ClaudeReviewRequest(context: "Now: Thu 12:00.", meals: [.init(label: "M1", speed: .normal)])

private func withReviews<Value>(_ transport: some HTTPTransport, key: String? = "test-key", _ test: @Sendable (any TestClientProtocol) async throws -> Value) async throws -> Value {
    var configuration = ServerConfiguration(databaseURL: testDatabaseURL)
    configuration.claude = key.map(ClaudeConfiguration.init(apiKey:))
    let app = try buildApplication(configuration, logger: testLogger, claudeTransport: transport)
    return try await app.test(.router, test)
}

private func expect(_ status: HTTPResponse.Status, _ response: TestResponse, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(response.status == status, sourceLocation: sourceLocation)
}

@Suite struct ClaudeReviewTests {
    @Test func withoutAKeyThereAreNoReviews() async throws {
        let fake = FakeAnthropic()
        try await withReviews(FakeTransport(fake: fake), key: nil) { client in
            let token = try await createAccount()
            let status = try await client.send(.get, "/v1/forecast/review", token: token)
            #expect(String(buffer: status.body) == #"{"available":false}"#)
            let response = try await client.send(.post, "/v1/forecast/review", token: token, json: question)
            #expect(response.status == .serviceUnavailable)
        }
        #expect(await fake.requests.isEmpty)
    }

    @Test func itNeedsAnAccount() async throws {
        let fake = FakeAnthropic()
        try await withReviews(FakeTransport(fake: fake)) { client in
            expect(.unauthorized, try await client.send(.get, "/v1/forecast/review", token: nil))
            expect(.unauthorized, try await client.send(.post, "/v1/forecast/review", token: "wrong", json: question))
        }
        #expect(await fake.requests.isEmpty)
    }

    @Test func theAnswerIsCheckedAndOnlyTheContextIsSent() async throws {
        let fake = FakeAnthropic(text: #"""
        {"summary":"Slower.","insulin_effect":{"evidence":"e","factor":5,"reason":"r"},
         "meals":[{"evidence":"e","meal":"M1","reason":"Fatty","speed":"slow"},{"evidence":"e","meal":"M7","reason":"?","speed":"fast"}]}
        """#)
        try await withReviews(FakeTransport(fake: fake)) { client in
            let token = try await createAccount()
            let status = try await client.send(.get, "/v1/forecast/review", token: token)
            #expect(String(buffer: status.body) == #"{"available":true}"#)
            let answer = try await client.decode(ClaudeReviewAnswer.self, .post, "/v1/forecast/review", token: token, json: question)
            #expect(answer.insulinEffect?.factor == claudeReviewInsulinRange.upperBound)
            #expect(answer.meals.map(\.meal) == ["M1"])
            #expect(answer.model == "claude-sonnet-5-6")
        }
        let sent = try #require(await fake.requests.first)
        #expect(sent.headers["x-api-key"] == "test-key")
        guard case let .object(body) = sent.body else { return #expect(Bool(false)) }
        #expect(body["model"] == .string("claude-sonnet-5-6"))
        #expect(body["messages"] == .array([.object(["role": .string("user"), "content": .string(question.context)])]))
        #expect(Set(body.keys) == ["model", "max_tokens", "fallbacks", "system", "messages", "output_config"])
    }

    @Test(arguments: [(401, "end_turn"), (429, "end_turn"), (400, "end_turn"), (500, "end_turn"), (200, "refusal"), (200, "max_tokens"), (200, "schema_enforcement_failed")])
    func anythingButACompleteAnswerIsAnError(_ status: Int, _ stopReason: String) async throws {
        let fake = FakeAnthropic()
        await fake.set(status: status, stopReason: stopReason)
        try await withReviews(FakeTransport(fake: fake)) { client in
            let token = try await createAccount()
            let response = try await client.send(.post, "/v1/forecast/review", token: token, json: question)
            #expect([.badGateway, .serviceUnavailable].contains(response.status))
            let message = try JSONDecoder().decode(ErrorReply.self, from: response.body).error
            #expect(!message.contains("test-key"))
        }
    }

    @Test func textThatIsNotTheSchemaAndATimeoutAreErrors() async throws {
        try await withReviews(FakeTransport(fake: FakeAnthropic(text: "Take 2 units"))) { client in
            let token = try await createAccount()
            expect(.badGateway, try await client.send(.post, "/v1/forecast/review", token: token, json: question))
        }
        try await withReviews(FailingTransport()) { client in
            let token = try await createAccount()
            expect(.gatewayTimeout, try await client.send(.post, "/v1/forecast/review", token: token, json: question))
        }
    }

    @Test func tooMuchTextAndTooManyReviewsAreRefused() async throws {
        let fake = FakeAnthropic()
        try await withReviews(FakeTransport(fake: fake)) { client in
            let token = try await createAccount()
            let long = ClaudeReviewRequest(context: String(repeating: "x", count: claudeReviewContextLimit + 1), meals: [])
            expect(.badRequest, try await client.send(.post, "/v1/forecast/review", token: token, json: long))
            for _ in 0..<ClaudeReviews.hourlyLimit {
                expect(.ok, try await client.send(.post, "/v1/forecast/review", token: token, json: question))
            }
            expect(.tooManyRequests, try await client.send(.post, "/v1/forecast/review", token: token, json: question))
        }
        #expect(await fake.requests.count == ClaudeReviews.hourlyLimit)
    }

    @Test func theKeyComesFromTheEnvironmentAndABlankOneIsNone() throws {
        #expect(try ServerConfiguration.fromEnvironment(["DATABASE_URL": "x"]).claude == nil)
        #expect(try ServerConfiguration.fromEnvironment(["DATABASE_URL": "x", "ANTHROPIC_API_KEY": " "]).claude == nil)
        #expect(try ServerConfiguration.fromEnvironment(["DATABASE_URL": "x", "ANTHROPIC_API_KEY": "k\n"]).claude?.apiKey == "k")
    }
}
