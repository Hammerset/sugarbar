import Foundation
import Hummingbird
import Logging
import PostgresNIO
import SugarbarCore

extension LiveActivityReply: ResponseEncodable {}

/// Keeps the Live Activity on each registered iPhone current, and starts the next one before iOS ends it.
struct LiveActivities: Sendable {
    /// How long a start may go unanswered before an iPhone that says it has none gets another.
    static let startPatience: TimeInterval = 15 * 60
    static let startExpiry: TimeInterval = 4 * 3600

    let db: PostgresClient
    let sender: LiveActivitySender
    let logger: Logger

    /// Runs right after the account's glucose was fetched, under the lock that keeps two runs apart.
    func run(accountId: Int64, sensorActivation: Date?, now: Date) async throws {
        let rows = try await rows(accountId)
        guard !rows.isEmpty else { return }
        let state = try await state(accountId: accountId, sensorActivation: sensorActivation, now: now)
        let fingerprint = Tokens.hash(String(decoding: try Self.encoded(state), as: UTF8.self))
        for row in rows {
            let plan = LiveActivityPlan(row: row, state: state, fingerprint: fingerprint, now: now)
            if plan.starts { try await start(row, accountId: accountId, state: state, now: now) }
            switch plan.send {
            case .update(let urgent):
                try await update(row, accountId: accountId, state: state, fingerprint: fingerprint, urgent: urgent, now: now)
            case .end:
                try await end(row, accountId: accountId, state: state, now: now)
            case nil: break
            }
        }
    }

    private func state(accountId: Int64, sensorActivation: Date?, now: Date) async throws -> LockScreenState {
        let data = AccountData(db: db, accountId: accountId, logger: logger)
        let settings = try await data.settings()
        let span = now.addingTimeInterval(-ServerAlerts.historySpan)...now
        let history = try await data.history(in: span, glooko: try await data.glooko())
        let meals = try await data.meals(in: span.lowerBound...now.addingTimeInterval(4 * 3600))
        return lockScreenState(
            readings: history.readings(in: span),
            sensorActivation: sensorActivation,
            forecast: forecastFromHistory(history, meals: meals, sensorActivation: sensorActivation, settings: settings, now: now),
            settings: settings,
            now: now
        )
    }

    private static func encoded(_ state: LockScreenState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(state)
    }

    private func push(_ event: LiveActivityPush.Event, _ state: LockScreenState, urgent: Bool, now: Date) -> LiveActivityPush {
        let staleDate = state.changesAt(after: now)
        // An update that arrives when iOS can no longer grey it in time is shown as Stale at once, so it is better dropped:
        // a newer one follows. A start is still worth having when the iPhone comes back online.
        var expires = staleDate.map { max($0.addingTimeInterval(-LiveActivityLifetime.shortestStaleDelay), now.addingTimeInterval(30)) }
            ?? now.addingTimeInterval(stalenessThreshold)
        if case .start = event { expires = now.addingTimeInterval(Self.startExpiry) }
        return LiveActivityPush(event: event, state: state, staleDate: staleDate, sentAt: now, expires: expires, isUrgent: urgent)
    }

    private func start(_ row: LiveActivityRow, accountId: Int64, state: LockScreenState, now: Date) async throws {
        guard let token = row.startToken else { return }
        // Noted before it is sent: a crash in between must not start a second one.
        try await db.query(
            "UPDATE live_activities SET start_sent_at = \(now) WHERE account_id = \(accountId) AND device_id = \(row.deviceId)", logger: logger
        )
        let result = await sender.send(push(.start(startedAt: now), state, urgent: true, now: now), to: token, environment: row.environment)
        switch result {
        case .delivered:
            logger.info("live activity started", metadata: ["account": "\(accountId)"])
        case .invalidToken(let reason):
            try await db.query(
                """
                UPDATE live_activities SET start_sent_at = NULL, start_token = NULL, last_error = \(reason)
                WHERE account_id = \(accountId) AND device_id = \(row.deviceId) AND start_token = \(token)
                """,
                logger: logger
            )
        case .failed(let reason):
            try await db.query(
                "UPDATE live_activities SET start_sent_at = NULL, last_error = \(reason) WHERE account_id = \(accountId) AND device_id = \(row.deviceId)",
                logger: logger
            )
        }
    }

    private func update(
        _ row: LiveActivityRow, accountId: Int64, state: LockScreenState, fingerprint: String, urgent: Bool, now: Date
    ) async throws {
        guard let token = row.updateToken else { return }
        switch await sender.send(push(.update, state, urgent: urgent, now: now), to: token, environment: row.environment) {
        case .delivered:
            let look = LiveActivityPlan.look(state, now: now)
            try await db.query(
                """
                UPDATE live_activities SET sent_fingerprint = \(fingerprint), sent_look = \(look),
                    urgent_at = \(urgent ? now : row.urgentAt), last_error = NULL
                WHERE account_id = \(accountId) AND device_id = \(row.deviceId) AND update_token = \(token)
                """,
                logger: logger
            )
        case .invalidToken(let reason):
            // Gone before its time: the user swiped it away, or it has a new token the app is about to send. Either way the app says what is next.
            logger.notice("live activity token dropped", metadata: ["account": "\(accountId)", "reason": "\(reason)"])
            try await forget(token, of: row, accountId: accountId, mayStart: false)
        case .failed(let reason):
            logger.warning("live activity push failed", metadata: ["account": "\(accountId)", "reason": "\(reason)"])
            try await db.query(
                "UPDATE live_activities SET last_error = \(reason) WHERE account_id = \(accountId) AND device_id = \(row.deviceId)", logger: logger
            )
        }
    }

    private func end(_ row: LiveActivityRow, accountId: Int64, state: LockScreenState, now: Date) async throws {
        guard let token = row.updateToken else { return }
        if case .failed = await sender.send(push(.end, state, urgent: true, now: now), to: token, environment: row.environment),
           now.timeIntervalSince(row.startedAt ?? now) < LiveActivityLifetime.maximum { return }
        try await forget(token, of: row, accountId: accountId, mayStart: row.mayStart)
    }

    private func forget(_ token: String, of row: LiveActivityRow, accountId: Int64, mayStart: Bool) async throws {
        try await db.query(
            """
            UPDATE live_activities SET update_token = NULL, activity_id = NULL, started_at = NULL, may_start = \(mayStart),
                sent_fingerprint = NULL, sent_look = NULL, urgent_at = NULL
            WHERE account_id = \(accountId) AND device_id = \(row.deviceId) AND update_token = \(token)
            """,
            logger: logger
        )
    }

    func rows(_ accountId: Int64) async throws -> [LiveActivityRow] {
        let result = try await db.query(
            """
            SELECT device_id, environment, frequent_updates, start_token, may_start, update_token, started_at, start_sent_at,
                sent_fingerprint, sent_look, urgent_at
            FROM live_activities WHERE account_id = \(accountId) ORDER BY device_id
            """,
            logger: logger
        )
        var rows: [LiveActivityRow] = []
        for try await (device, environment, frequent, startToken, mayStart, updateToken, startedAt, startSentAt, fingerprint, look, urgentAt) in result.decode(
            (String, String, Bool, String?, Bool, String?, Date?, Date?, String?, String?, Date?).self
        ) {
            guard let environment = PushDevice.Environment(rawValue: environment) else { continue }
            rows.append(LiveActivityRow(
                deviceId: device, environment: environment, frequentUpdates: frequent, startToken: startToken, mayStart: mayStart,
                updateToken: updateToken, startedAt: startedAt, startSentAt: startSentAt, sentFingerprint: fingerprint, sentLook: look, urgentAt: urgentAt
            ))
        }
        return rows
    }

    // MARK: Routes

    static func register(
        request: Request, context: AppContext, db: PostgresClient, pushes: Bool, now: Date = Date()
    ) async throws -> LiveActivityReply {
        let accountId = try context.accountId
        let body = try await request.decode(as: LiveActivityRegistration.self, context: context)
        return try await store(body, accountId: accountId, db: db, pushes: pushes, now: now, logger: context.logger)
    }

    static func store(
        _ body: LiveActivityRegistration, accountId: Int64, db: PostgresClient, pushes: Bool, now: Date, logger: Logger
    ) async throws -> LiveActivityReply {
        guard UUID(uuidString: body.deviceId) != nil else { throw APIError.badRequest("deviceId must be a UUID") }
        guard let environment = PushDevice.Environment(rawValue: body.environment) else {
            throw APIError.badRequest("environment must be development or production")
        }
        guard [body.startToken, body.running?.token].compactMap(\.self).allSatisfy(isValidToken) else {
            throw APIError.badRequest("tokens must be in hex")
        }
        let startedAt = body.running.map { Date(timeIntervalSince1970: TimeInterval($0.startedAt)) }
        let impatient = now.addingTimeInterval(-startPatience)
        let rows = try await db.query(
            """
            INSERT INTO live_activities AS l
                (account_id, device_id, environment, frequent_updates, start_token, may_start, activity_id, update_token, started_at)
            VALUES (\(accountId), \(body.deviceId), \(environment.rawValue), \(body.frequentUpdates), \(body.startToken?.lowercased()),
                \(body.mayStart), \(body.running?.id), \(body.running?.token.lowercased()), \(startedAt))
            ON CONFLICT (account_id, device_id) DO UPDATE SET
                environment = excluded.environment, frequent_updates = excluded.frequent_updates, may_start = excluded.may_start,
                start_token = excluded.start_token, activity_id = excluded.activity_id, update_token = excluded.update_token,
                started_at = excluded.started_at, updated_at = now(),
                start_sent_at = CASE
                    WHEN excluded.activity_id IS NULL AND l.start_sent_at > \(impatient) THEN l.start_sent_at
                    WHEN excluded.activity_id = l.activity_id THEN l.start_sent_at
                    END,
                sent_fingerprint = CASE WHEN excluded.update_token = l.update_token THEN l.sent_fingerprint END,
                sent_look = CASE WHEN excluded.update_token = l.update_token THEN l.sent_look END,
                urgent_at = CASE WHEN excluded.update_token = l.update_token THEN l.urgent_at END
            RETURNING last_error
            """,
            logger: logger
        )
        var lastError: String?
        for try await error in rows.decode(String?.self) { lastError = error }
        return LiveActivityReply(pushes: pushes, lastError: lastError)
    }

    static func remove(request: Request, context: AppContext, db: PostgresClient) async throws -> RemovedResponse {
        let accountId = try context.accountId
        let device = try context.parameters.require("device")
        var removed = 0
        for try await _ in try await db.query(
            "DELETE FROM live_activities WHERE account_id = \(accountId) AND device_id = \(device) RETURNING 1", logger: context.logger
        ).decode(Int32.self) {
            removed += 1
        }
        return RemovedResponse(removed: removed)
    }

    /// Longer than a device token's, and Apple says not to assume a size.
    static func isValidToken(_ token: String) -> Bool {
        (32...1024).contains(token.count) && token.allSatisfy(\.isHexDigit)
    }
}
