import Foundation
import HummingbirdTesting
import PostgresNIO
import enum SugarbarCore.AlertLevel
import struct SugarbarCore.AlertSettings
import enum SugarbarCore.LiveActivityLifetime
import struct SugarbarCore.LiveActivityRegistration
import struct SugarbarCore.LiveActivityReply
import Synchronization
import Testing
@testable import SugarbarServer

private final class FakeActivityPush: LiveActivitySender {
    struct Sent: Equatable { let event: LiveActivityPush.Event; let token: String; let urgent: Bool }
    private let state = Mutex<(result: PushResult, sent: [Sent])>((.delivered, []))

    func answer(_ result: PushResult) { state.withLock { $0.result = result } }
    /// What was sent since the last call.
    func take() -> [Sent] { state.withLock { let sent = $0.sent; $0.sent = []; return sent } }

    func send(_ push: LiveActivityPush, to token: String, environment: PushDevice.Environment) async -> PushResult {
        state.withLock { $0.sent.append(Sent(event: push.event, token: token, urgent: push.isUrgent)); return $0.result }
    }
}

private let alertsOn = AlertSettings(isEnabled: true, enabledLevels: Set(AlertLevel.allCases), lowRepeatInterval: 20 * 60, highRepeatInterval: 60 * 60)

private struct Harness: Sendable {
    let accountToken: String
    let client: any TestClientProtocol
    let glucose: FakeGlucose
    let alerts: FakePush
    let push: FakeActivityPush
    let clock: TestClock
    let deviceId = UUID().uuidString
    let run: @Sendable () async throws -> Void
    let store: @Sendable (LiveActivityRegistration) async throws -> Void

    static let startToken = String(repeating: "0a", count: 80)
    static func updateToken(_ n: Int) -> String { String(repeating: "\(n)f", count: 80) }

    func registration(running n: Int?, startedAt: Date? = nil, mayStart: Bool = true) -> LiveActivityRegistration {
        LiveActivityRegistration(
            deviceId: deviceId, environment: "development", frequentUpdates: true, startToken: Self.startToken,
            running: n.map { .init(id: "activity-\($0)", token: Self.updateToken($0), startedAt: Int((startedAt ?? clock.now).timeIntervalSince1970)) },
            mayStart: mayStart
        )
    }

    func tick(after seconds: TimeInterval = 60) async throws -> [FakeActivityPush.Sent] {
        clock.advance(seconds)
        try await run()
        return push.take()
    }
}

private func withActivities(_ body: @Sendable @escaping (Harness) async throws -> Void) async throws {
    let name = "live-\(UUID().uuidString)"
    let output = try await AdminCommand.createAccount(name: name).run(ServerConfiguration(databaseURL: testDatabaseURL), logger: testLogger)
    let token = String(output.split(separator: "\n").last!)
    let logins = LibreCredentialsFile(path: FileManager.default.temporaryDirectory.appending(path: "libre-\(UUID().uuidString).json").path)
    try logins.set(account: name, credentials: LibreCredentials(email: "follower@example.com", password: "secret"))
    defer { try? FileManager.default.removeItem(atPath: logins.path) }

    // Whole seconds, as LibreLinkUp gives them: a Reading is never stored ahead of the clock.
    let clock = TestClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
    let glucose = FakeGlucose(clock: clock)
    let push = FakeActivityPush()
    let alerts = FakePush()
    let db = PostgresClient(configuration: try postgresConfiguration(url: testDatabaseURL), backgroundLogger: testLogger)
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { await db.run() }
        defer { group.cancelAll() }
        let service = ServerAlerts(
            db: db, logins: logins, source: glucose, sender: alerts,
            liveActivities: LiveActivities(db: db, sender: push, logger: testLogger), logger: testLogger, now: { clock.now }
        )
        try await withServer { client in
            var accountId: Int64 = 0
            for try await id in try await db.query("SELECT id FROM accounts WHERE name = \(name)").decode(Int64.self) { accountId = id }
            let id = accountId
            try await body(Harness(
                accountToken: token, client: client, glucose: glucose, alerts: alerts, push: push, clock: clock,
                run: { try await service.tick() },
                store: { _ = try await LiveActivities.store($0, accountId: id, db: db, pushes: true, now: clock.now, logger: testLogger) }
            ))
        }
    }
}

@Suite(.serialized) struct LiveActivitiesTests {
    @Test func everyReadingIsPushedMostlyAtLowPriority() async throws {
        try await withActivities { h in
            try await h.store(h.registration(running: 1))
            var urgent: [Bool] = []
            for _ in 0..<7 {
                let sent = try await h.tick()
                #expect(sent.map(\.event) == [.update])
                #expect(sent.map(\.token) == [Harness.updateToken(1)])
                urgent += sent.map(\.urgent)
            }
            #expect(urgent == [true, false, false, true, false, false, true])

            h.glucose.set(3.5)
            #expect(try await h.tick().map(\.urgent) == [true])
        }
    }

    @Test func aFailedPushIsTriedAgainAndAnOldReadingIsNotSentTwice() async throws {
        try await withActivities { h in
            try await h.store(h.registration(running: 1))
            h.push.answer(.failed("TooManyRequests"))
            #expect(try await h.tick().count == 1)
            h.push.answer(.delivered)
            h.glucose.fail(.httpError(status: 502))
            #expect(try await h.tick(after: 5).count == 1)
            #expect(try await h.tick(after: 1).isEmpty)
            _ = try await h.tick(after: 400)
            #expect(try await h.tick(after: 60).isEmpty)
        }
    }

    @Test func beforeEightHoursTheNextOneStartsAndTakesOverWhenItsTokenArrives() async throws {
        try await withActivities { h in
            try await h.store(h.registration(running: 1))
            let renewal = try await h.tick(after: LiveActivityLifetime.renewAfter)
            #expect(renewal.map(\.event) == [.start(startedAt: h.clock.now), .update])
            #expect(renewal.map(\.token) == [Harness.startToken, Harness.updateToken(1)])
            #expect(try await h.tick().map(\.event) == [.update])

            try await h.store(h.registration(running: 2))
            let next = try await h.tick()
            #expect(next == [.init(event: .update, token: Harness.updateToken(2), urgent: true)])

            let again = try await h.tick(after: LiveActivityLifetime.renewAfter)
            #expect(again.map(\.event).first == .start(startedAt: h.clock.now))
        }
    }

    @Test func aRenewalTheAppNeverAnswersIsNotRepeatedAndTheOldOneIsTakenDown() async throws {
        try await withActivities { h in
            try await h.store(h.registration(running: 1))
            _ = try await h.tick(after: LiveActivityLifetime.renewAfter)
            let last = try await h.tick(after: LiveActivityLifetime.endAfter - LiveActivityLifetime.renewAfter)
            #expect(last.map(\.event) == [.end])
            #expect(try await h.tick(after: 3600).isEmpty)

            // The app was woken at last and has none.
            try await h.store(h.registration(running: nil))
            #expect(try await h.tick().map(\.event) == [.start(startedAt: h.clock.now)])
        }
    }

    @Test func aFailedStartIsTriedAgain() async throws {
        try await withActivities { h in
            try await h.store(h.registration(running: nil))
            h.push.answer(.failed("InternalServerError"))
            #expect(try await h.tick().count == 1)
            h.push.answer(.delivered)
            #expect(try await h.tick().count == 1)
            #expect(try await h.tick().isEmpty)
        }
    }

    @Test func oneTheUserSwipedAwayIsNotStartedAgainUntilTheAppSaysSo() async throws {
        try await withActivities { h in
            try await h.store(h.registration(running: 1))
            h.push.answer(.invalidToken("ExpiredToken"))
            _ = try await h.tick()
            h.push.answer(.delivered)
            #expect(try await h.tick().isEmpty)
            try await h.store(h.registration(running: nil, mayStart: false))
            #expect(try await h.tick().isEmpty)
            try await h.store(h.registration(running: nil))
            #expect(try await h.tick().map(\.event) == [.start(startedAt: h.clock.now)])
        }
    }

    @Test func aLiveActivityThatFailsHoldsNoAlertBack() async throws {
        try await withActivities { h in
            let settings = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(alertsOn))
            _ = try await h.client.sync(token: h.accountToken, changes: [Change(kind: "alerts", id: "default", updatedAt: iso(0), payload: settings)])
            _ = try await h.client.send(.post, "/v1/push/devices", token: h.accountToken, json: ["token": String(repeating: "ab", count: 32), "environment": "development", "platform": "ios"])
            try await h.store(h.registration(running: 1))
            h.push.answer(.failed("PayloadTooLarge"))
            h.glucose.set(3.5)
            #expect(try await h.tick().count == 1)
            #expect(h.alerts.sent.map(\.title) == ["Low: 3.5 →"])
        }
    }

    @Test func theAppRegistersAndRemovesItselfOverHTTP() async throws {
        try await withActivities { h in
            let reply = try await h.client.decode(LiveActivityReply.self, .post, "/v1/push/live-activity", token: h.accountToken, json: h.registration(running: 1))
            #expect(reply == LiveActivityReply(pushes: false))
            #expect(try await h.tick().count == 1)

            var bad = h.registration(running: 1)
            bad.startToken = "not a token"
            #expect(try await h.client.send(.post, "/v1/push/live-activity", token: h.accountToken, json: bad).status == .badRequest)
            #expect(try await h.client.send(.post, "/v1/push/live-activity", token: nil, json: bad).status == .unauthorized)

            let removed = try await h.client.decode(RemovedReply.self, .delete, "/v1/push/live-activity/\(h.deviceId)", token: h.accountToken)
            #expect(removed.removed == 1)
            #expect(try await h.tick().isEmpty)
        }
    }
}
