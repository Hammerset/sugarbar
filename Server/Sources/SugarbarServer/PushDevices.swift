import Foundation
import Hummingbird
import Logging
import PostgresNIO
import SugarbarCore

struct PushDevice: Codable, Equatable, Sendable {
    enum Environment: String, Codable, Sendable { case development, production }
    enum Platform: String, Codable, Sendable { case ios, macos }

    let token: String
    let environment: Environment
    let platform: Platform

    /// What the apps compare against their own token in the synced status, so the token itself is not synced.
    var reference: String { String(Tokens.hash(token).prefix(16)) }
}

struct PushTestResponse: ResponseEncodable {
    struct Item: Encodable { let device: String; let result: String }
    let results: [Item]
}

struct RemovedResponse: ResponseEncodable { let removed: Int }

struct ServerAlertStatusResponse: ResponseEncodable { let status: JSONValue? }

/// Device tokens are per device, so they have their own endpoint rather than synced records, which every device pulls.
enum PushDevices {
    static func register(request: Request, context: AppContext, db: PostgresClient) async throws -> HealthResponse {
        let accountId = try context.accountId
        let device = try await request.decode(as: PushDevice.self, context: context)
        guard isValidToken(device.token) else { throw APIError.badRequest("token must be the device token in hex") }
        try await db.query(
            """
            INSERT INTO push_devices (account_id, token, environment, platform)
            VALUES (\(accountId), \(device.token.lowercased()), \(device.environment.rawValue), \(device.platform.rawValue))
            ON CONFLICT (account_id, token) DO UPDATE
            SET environment = excluded.environment, platform = excluded.platform, updated_at = now()
            """,
            logger: context.logger
        )
        return HealthResponse(status: "ok")
    }

    static func remove(request: Request, context: AppContext, db: PostgresClient) async throws -> RemovedResponse {
        let accountId = try context.accountId
        let token = try context.parameters.require("token").lowercased()
        var removed = 0
        for try await _ in try await db.query(
            "DELETE FROM push_devices WHERE account_id = \(accountId) AND token = \(token) RETURNING 1", logger: context.logger
        ).decode(Int32.self) {
            removed += 1
        }
        return RemovedResponse(removed: removed)
    }

    struct TestRequest: Decodable {
        var kind: String?
    }

    static func test(request: Request, context: AppContext, db: PostgresClient, sender: PushSender?) async throws -> PushTestResponse {
        let accountId = try context.accountId
        guard let sender else { throw APIError(.serviceUnavailable, "push is not set up on this server") }
        let kind = (try? await request.decode(as: TestRequest.self, context: context))?.kind
        let message: PushMessage
        switch kind {
        case nil:
            message = PushMessage(
                title: "Sugarbar test alert",
                body: "Alerts from the server reach this device.",
                family: "test",
                level: .timeSensitive
            )
        case "headingLow":
            let settings = try await AccountData(db: db, accountId: accountId, logger: context.logger).settings()
            message = headingLowTest(settings: settings, now: Date())
        default:
            throw APIError(.badRequest, "unknown test kind")
        }
        var results: [PushTestResponse.Item] = []
        for device in try await devices(accountId: accountId, db: db, logger: context.logger) {
            let result = await sender.send(message, to: device)
            try await record(result, for: device, accountId: accountId, db: db, logger: context.logger)
            results.append(.init(device: device.reference, result: describe(result)))
        }
        return PushTestResponse(results: results)
    }

    /// A Heading low as the alert loop would push it for a Reading 1.5 above the account's predicted-low threshold,
    /// crossing it in about 10 minutes. Alert state is not read or written.
    static func headingLowTest(settings: Settings, now: Date) -> PushMessage {
        var alerts = settings.alerts
        alerts.isEnabled = true
        alerts.predictsLow = true
        let threshold = alerts.predictedLowThreshold ?? settings.thresholds.low
        let latest = SugarbarCore.Reading(value: threshold + 1.5, timestamp: now, trend: .falling)
        let points = stride(from: 0.0, through: 60, by: 5).map {
            ForecastPoint(date: now.addingTimeInterval($0 * 60), value: max(threshold - 1, latest.value - 0.16 * $0))
        }
        let forecast = Forecast(points: points, insulinOnBoard: 0, carbsOnBoard: 0, lowCrossing: nil, highCrossing: nil, hasRecentReadings: true)
        let condition = forecastAlertConditions(
            forecast: forecast, latest: latest, now: now, thresholds: settings.thresholds, settings: alerts
        ).first { $0.family == ForecastAlertFamily.low }
        return PushMessage(
            title: "TEST · " + (condition?.title ?? "Heading low"),
            body: condition?.body ?? "",
            family: ForecastAlertFamily.low,
            level: .timeSensitive
        )
    }

    static func devices(accountId: Int64, db: PostgresClient, logger: Logger) async throws -> [PushDevice] {
        var devices: [PushDevice] = []
        for try await (token, environment, platform) in try await db.query(
            "SELECT token, environment, platform FROM push_devices WHERE account_id = \(accountId) ORDER BY created_at",
            logger: logger
        ).decode((String, String, String).self) {
            guard let environment = PushDevice.Environment(rawValue: environment), let platform = PushDevice.Platform(rawValue: platform) else { continue }
            devices.append(PushDevice(token: token, environment: environment, platform: platform))
        }
        return devices
    }

    struct Health: Equatable, Sendable {
        var reference: String
        /// Why the last push to this device failed; nil once one gets through.
        var lastError: String?
    }

    static func health(accountId: Int64, db: PostgresClient, logger: Logger) async throws -> [Health] {
        var devices: [Health] = []
        for try await (token, lastError) in try await db.query(
            "SELECT token, last_error FROM push_devices WHERE account_id = \(accountId)", logger: logger
        ).decode((String, String?).self) {
            devices.append(Health(reference: String(Tokens.hash(token).prefix(16)), lastError: lastError))
        }
        return devices
    }

    static func status(context: AppContext, db: PostgresClient) async throws -> ServerAlertStatusResponse {
        let accountId = try context.accountId
        for try await payload in try await db.query(
            """
            SELECT payload::text FROM records
            WHERE account_id = \(accountId) AND kind = \(ServerAlerts.statusKind) AND id = 'status' AND NOT deleted
            """,
            logger: context.logger
        ).decode(String.self) {
            return ServerAlertStatusResponse(status: try JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)))
        }
        return ServerAlertStatusResponse(status: nil)
    }

    static func record(_ result: PushResult, for device: PushDevice, accountId: Int64, db: PostgresClient, logger: Logger) async throws {
        switch result {
        case .delivered:
            try await db.query(
                "UPDATE push_devices SET last_error = NULL, last_sent_at = now() WHERE account_id = \(accountId) AND token = \(device.token)",
                logger: logger
            )
        case .invalidToken(let reason):
            logger.notice("push token dropped", metadata: ["account": "\(accountId)", "device": "\(device.reference)", "reason": "\(reason)"])
            try await db.query("DELETE FROM push_devices WHERE account_id = \(accountId) AND token = \(device.token)", logger: logger)
        case .failed(let reason):
            logger.warning("push failed", metadata: ["account": "\(accountId)", "device": "\(device.reference)", "reason": "\(reason)"])
            try await db.query(
                "UPDATE push_devices SET last_error = \(reason) WHERE account_id = \(accountId) AND token = \(device.token)",
                logger: logger
            )
        }
    }

    static func describe(_ result: PushResult) -> String {
        switch result {
        case .delivered: "delivered"
        case .invalidToken(let reason): "removed: \(reason)"
        case .failed(let reason): "failed: \(reason)"
        }
    }

    static func isValidToken(_ token: String) -> Bool {
        (32...200).contains(token.count) && token.allSatisfy(\.isHexDigit)
    }
}
