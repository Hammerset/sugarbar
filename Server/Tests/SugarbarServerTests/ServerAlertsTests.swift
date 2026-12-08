import AsyncHTTPClient
import Crypto
import Foundation
import HummingbirdTesting
import PostgresNIO
import enum SugarbarCore.AlertLevel
import struct SugarbarCore.AlertSettings
import struct SugarbarCore.GraphSnapshot
import enum SugarbarCore.LibreLinkUpError
import struct SugarbarCore.Reading
import struct SugarbarCore.Settings
import struct SugarbarCore.TherapySettings
import enum SugarbarCore.Trend
import Synchronization
import Testing
@testable import SugarbarServer

final class FakeGlucose: GlucoseSource {
    private let next = Mutex<Result<Double, LibreLinkUpError>>(.success(6))
    private let trend = Mutex<Trend>(.stable)
    let clock: TestClock

    init(clock: TestClock) { self.clock = clock }

    func set(_ value: Double, trend arrow: Trend = .stable) {
        next.withLock { $0 = .success(value) }
        trend.withLock { $0 = arrow }
    }
    func fail(_ error: LibreLinkUpError) { next.withLock { $0 = .failure(error) } }

    func graph(for credentials: LibreCredentials) async throws -> GraphSnapshot {
        let value = try next.withLock { $0 }.get()
        let now = clock.now
        return GraphSnapshot(
            latest: SugarbarCore.Reading(value: value, timestamp: now, trend: trend.withLock { $0 }),
            history: [],
            sensorActivation: now.addingTimeInterval(-2 * 86400)
        )
    }
}

final class FakePush: PushSender {
    private let state = Mutex<(result: PushResult, sent: [PushMessage])>((.delivered, []))

    func answer(_ result: PushResult) { state.withLock { $0.result = result } }
    var sent: [PushMessage] { state.withLock { $0.sent } }

    func send(_ message: PushMessage, to device: PushDevice) async -> PushResult {
        state.withLock { $0.sent.append(message); return $0.result }
    }
}

struct AlertsHarness: Sendable {
    let token: String
    let device: String
    let run: @Sendable () async throws -> Void
    let client: any TestClientProtocol
    let glucose: FakeGlucose
    let push: FakePush
    let clock: TestClock

    func status() async throws -> JSONValue? {
        try await client.syncAll(token: token).last { $0.kind == ServerAlerts.statusKind }?.payload
    }
}

/// An account with alerts on for every Band, a LibreLinkUp login on the server and one registered iPhone.
func withAlerts(_ body: @Sendable @escaping (AlertsHarness) async throws -> Void) async throws {
    let name = "alerts-\(UUID().uuidString)"
    let output = try await AdminCommand.createAccount(name: name).run(ServerConfiguration(databaseURL: testDatabaseURL), logger: testLogger)
    let token = String(output.split(separator: "\n").last!)
    let logins = LibreCredentialsFile(path: FileManager.default.temporaryDirectory.appending(path: "libre-\(UUID().uuidString).json").path)
    try logins.set(account: name, credentials: LibreCredentials(email: "follower@example.com", password: "secret"))
    defer { try? FileManager.default.removeItem(atPath: logins.path) }

    let clock = TestClock()
    let glucose = FakeGlucose(clock: clock)
    let push = FakePush()
    let db = PostgresClient(configuration: try postgresConfiguration(url: testDatabaseURL), backgroundLogger: testLogger)
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { await db.run() }
        defer { group.cancelAll() }
        let alerts = ServerAlerts(db: db, logins: logins, source: glucose, sender: push, logger: testLogger, now: { clock.now })
        try await withServer { client in
            let settings = AlertSettings(isEnabled: true, enabledLevels: Set(AlertLevel.allCases), lowRepeatInterval: 20 * 60, highRepeatInterval: 60 * 60)
            let payload = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(settings))
            _ = try await client.sync(token: token, changes: [Change(kind: "alerts", id: "default", updatedAt: iso(0), payload: payload)])
            let device = String(repeating: "ab", count: 32)
            let registered = try await client.send(.post, "/v1/push/devices", token: token, json: ["token": device, "environment": "development", "platform": "ios"])
            #expect(registered.status == .ok)
            try await body(AlertsHarness(token: token, device: device, run: { try await alerts.tick() }, client: client, glucose: glucose, push: push, clock: clock))
        }
    }
}

@Suite(.serialized) struct ServerAlertsTests {
    @Test func aLowPushesOnceWhileItLastsAndAgainAfterItResolves() async throws {
        try await withAlerts { h in
            h.glucose.set(3.5)
            for _ in 0..<3 {
                try await h.run()
                h.clock.advance(60)
            }
            #expect(h.push.sent.map(\.title) == ["Low: 3.5 →"])
            #expect(h.push.sent.first?.level == .timeSensitive)

            h.clock.advance(20 * 60)
            try await h.run()
            #expect(h.push.sent.count == 2)
            #expect(h.push.sent.last?.title.hasPrefix("Still low") == true)

            h.glucose.set(6.2)
            h.clock.advance(60)
            try await h.run()
            h.glucose.set(3.6)
            h.clock.advance(60)
            try await h.run()
            #expect(h.push.sent.map(\.title).last == "Low: 3.6 →")
            #expect(h.push.sent.count == 3)
        }
    }

    @Test func aForecastLowPushesOnceBeforeTheLowAndTheLowStillPushes() async throws {
        try await withAlerts { h in
            let therapy = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)))
            _ = try await h.client.sync(token: h.token, changes: [Change(kind: "therapy", id: "default", updatedAt: iso(0), payload: therapy)])
            for value in stride(from: 6.4, through: 4.8, by: -0.2) {
                h.glucose.set(value, trend: .falling)
                try await h.run()
                h.clock.advance(60)
            }
            let headingLow = h.push.sent.filter { $0.family == "forecast.low" }
            #expect(headingLow.count == 1)
            #expect(headingLow.first?.title.hasPrefix("Heading low: ") == true)
            #expect(headingLow.first?.level == .timeSensitive)

            h.glucose.set(3.7)
            try await h.run()
            #expect(h.push.sent.last?.title == "Low: 3.7 →")
            #expect(h.push.sent.filter { $0.family == "forecast.low" }.count == 1)
        }
    }

    @Test func anAlertNoDeviceTookIsSentAgainAndTheStatusSaysPushIsFailingUntilOneGetsThrough() async throws {
        try await withAlerts { h in
            h.glucose.set(3.2)
            h.push.answer(.failed("InvalidProviderToken"))
            try await h.run()
            let failing = try await h.client.decode(StatusReply.self, .get, "/v1/push/status", token: h.token).status?.objectValue
            #expect(failing?["state"] == .string("failing"))
            #expect(failing?["devices"] == .array([]))

            h.push.answer(.delivered)
            h.clock.advance(60)
            try await h.run()
            h.clock.advance(60)
            try await h.run()
            #expect(h.push.sent.map(\.title) == ["Low: 3.2 →", "Low: 3.2 →"])
            let recovered = try await h.client.decode(StatusReply.self, .get, "/v1/push/status", token: h.token).status?.objectValue
            #expect(recovered?["state"] == .string("ok"))
            #expect(recovered?["devices"] == .array([.string(String(Tokens.hash(h.device).prefix(16)))]))
        }
    }

    @Test func aTokenAppleRejectsIsDroppedAndNoLongerListed() async throws {
        try await withAlerts { h in
            try await h.run()
            let reference = String(Tokens.hash(h.device).prefix(16))
            #expect(try await h.status() == .object(["state": .string("ok"), "devices": .array([.string(reference)]), "checkedAt": .string(Timestamps.format(h.clock.now))]))

            h.glucose.set(3.0)
            h.push.answer(.invalidToken("Unregistered"))
            h.clock.advance(60)
            try await h.run()
            h.clock.advance(60)
            try await h.run()
            #expect(h.push.sent.count == 1)
            #expect(try await h.status()?.objectValue?["devices"] == .array([]))
        }
    }

    @Test func theStatusTurnsFailingWhenLibreLinkUpStopsAnswering() async throws {
        try await withAlerts { h in
            try await h.run()
            h.glucose.fail(.httpError(status: 502))
            for _ in 0..<6 {
                h.clock.advance(60)
                try await h.run()
            }
            #expect(try await h.status()?.objectValue?["state"] == .string("failing"))

            h.glucose.set(6)
            h.clock.advance(60)
            try await h.run()
            #expect(try await h.status()?.objectValue?["state"] == .string("ok"))
        }
    }

    @Test func registeringTheSameTokenTwiceKeepsOneDeviceAndMalformedTokensAreRefused() async throws {
        try await withAlerts { h in
            let again = try await h.client.send(.post, "/v1/push/devices", token: h.token, json: ["token": h.device.uppercased(), "environment": "production", "platform": "ios"])
            #expect(again.status == .ok)
            let bad = try await h.client.send(.post, "/v1/push/devices", token: h.token, json: ["token": "not-a-token", "environment": "production", "platform": "ios"])
            #expect(bad.status == .badRequest)
            let removed = try await h.client.decode(RemovedReply.self, .delete, "/v1/push/devices/\(h.device)", token: h.token)
            #expect(removed.removed == 1)
        }
    }
}

@Test func aTestHeadingLowIsTheRealAlertMarkedAsATest() {
    var settings = SugarbarCore.Settings.default
    #expect(PushDevices.headingLowTest(settings: settings, now: Date()) == PushMessage(
        title: "TEST · Heading low: 5.4 ↘",
        body: "Predicted below 3.9 in about 10 min. Check, and consider carbs.",
        family: "forecast.low",
        level: .timeSensitive
    ))
    settings.alerts.predictedLowThreshold = 4.5
    #expect(PushDevices.headingLowTest(settings: settings, now: Date()).body.hasPrefix("Predicted below 4.5"))
}

struct RemovedReply: Decodable { let removed: Int }

struct StatusReply: Decodable { let status: JSONValue? }

extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case .object(let object) = self { return object }
        return nil
    }
}

@Test func theAPNsProviderTokenIsAnES256JWTApplesKeyCheckAccepts() throws {
    let key = P256.Signing.PrivateKey()
    let configuration = APNsConfiguration(keyId: "ABC123DEFG", teamId: "LFS5XF8RYC", topic: "com.sugarbar.Sugarbar", privateKeyPEM: key.pemRepresentation)
    let client = try APNsClient(configuration: configuration, http: HTTPClient.shared)
    let parts = try client.providerToken().split(separator: ".").map(String.init)
    func decoded(_ part: String) -> Data {
        var base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)!
    }
    let header = try JSONDecoder().decode([String: String].self, from: decoded(parts[0]))
    #expect(header == ["alg": "ES256", "kid": "ABC123DEFG"])
    let signature = try P256.Signing.ECDSASignature(rawRepresentation: decoded(parts[2]))
    #expect(key.publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
}
