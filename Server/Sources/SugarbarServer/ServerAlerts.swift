import Foundation
import Logging
import PostgresNIO
import ServiceLifecycle
import SugarbarCore

/// Polls LibreLinkUp for every account with a login on the server, stores the Readings, and runs the
/// apps' own Alert and Early Warning logic on them, pushing what it raises to the account's devices.
/// The per-account `AlertState` lives in `alert_state`, so a condition alerts once however many runs see it.
actor ServerAlerts: Service {
    static let statusKind = "serverAlerts"
    static let lock: Int32 = 4
    /// The app takes over again when the status is older than this; see `ServerAlertStatus` in SugarbarCore.
    static let heartbeat: TimeInterval = 10 * 60
    /// Without a fresh graph for this long the server reports itself failing, so the apps alert on their own.
    static let failingAfter: TimeInterval = 5 * 60
    static let signInRetry: TimeInterval = 30 * 60
    static let historySpan: TimeInterval = 8 * 3600
    static let signInFailed = "The LibreLinkUp sign-in on the server failed"

    private let db: PostgresClient
    private let logger: Logger
    private let logins: LibreCredentialsFile
    private let source: GlucoseSource
    private let sender: PushSender?
    private let criticalAlerts: Bool
    private let liveActivities: LiveActivities?
    private let interval: Duration
    private let now: @Sendable () -> Date

    init(
        db: PostgresClient,
        logins: LibreCredentialsFile,
        source: GlucoseSource,
        sender: PushSender?,
        criticalAlerts: Bool = false,
        liveActivities: LiveActivities? = nil,
        interval: Duration = .seconds(60),
        logger: Logger,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.db = db
        self.logins = logins
        self.source = source
        self.sender = sender
        self.criticalAlerts = criticalAlerts
        self.liveActivities = liveActivities
        self.interval = interval
        self.logger = logger
        self.now = now
    }

    func run() async throws {
        try await Migrations.run(on: db, logger: logger)
        while !Task.isCancelled && !Task.isShuttingDownGracefully {
            do {
                try await tick()
            } catch {
                logger.error("alert run failed", metadata: ["error.type": "\(type(of: error))"])
            }
            let interval = interval
            try? await cancelWhenGracefulShutdown { try await Task.sleep(for: interval) }
        }
    }

    func tick() async throws {
        let logins = try logins.load()
        guard !logins.isEmpty else { return }
        var accounts: [(Int64, String)] = []
        for try await account in try await db.query(
            "SELECT id, name FROM accounts WHERE name = ANY(\(Array(logins.keys))) ORDER BY id", logger: logger
        ).decode((Int64, String).self) {
            accounts.append(account)
        }
        for (id, name) in accounts {
            guard let login = logins[name] else { continue }
            do {
                // Held until this transaction ends, so a run that overlaps another never pushes twice.
                try await db.withTransaction(logger: logger) { connection in
                    guard try await self.tryLock(id, on: connection) else { return }
                    try await self.process(accountId: id, login: login)
                    // After the Alerts, and on its own: nothing that goes wrong here may hold one back.
                    await self.updateLiveActivities(accountId: id)
                }
            } catch {
                logger.error("alert run failed for account", metadata: ["account": "\(id)", "error.type": "\(type(of: error))"])
            }
        }
    }

    private func tryLock(_ accountId: Int64, on connection: PostgresConnection) async throws -> Bool {
        for try await taken in try await connection.query(
            "SELECT pg_try_advisory_xact_lock(\(Self.lock), \(Int32(truncatingIfNeeded: accountId)))", logger: logger
        ).decode(Bool.self) {
            return taken
        }
        return false
    }

    private func updateLiveActivities(accountId: Int64) async {
        guard let liveActivities else { return }
        do {
            try await liveActivities.run(accountId: accountId, sensorActivation: try await load(accountId)?.sensorActivation, now: now())
        } catch {
            logger.error("live activity run failed for account", metadata: ["account": "\(accountId)", "error.type": "\(type(of: error))"])
        }
    }

    // MARK: One account

    struct Row {
        var state = AlertState()
        var sensorActivation: Date?
        var lastGraphAt: Date?
        var failures = 0
        var retryAt: Date?
        var lastError: String?
        var statusFingerprint: String?
        var statusWrittenAt: Date?
    }

    private func process(accountId: Int64, login: LibreCredentials) async throws {
        var row = try await load(accountId) ?? Row()
        let date = now()
        if row.retryAt.map({ $0 <= date }) ?? true {
            await fetch(accountId: accountId, login: login, row: &row, now: date)
        }
        let devices = try await PushDevices.devices(accountId: accountId, db: db, logger: logger)
        var results: [(PushResult, PushDevice)] = []
        if let sender, !devices.isEmpty {
            (row.state, results) = try await evaluate(accountId: accountId, row: row, devices: devices, sender: sender, now: date)
        }
        // Saved first: a database error while recording results must not resend a push that went out.
        try await save(accountId, row)
        for (result, device) in results {
            try await PushDevices.record(result, for: device, accountId: accountId, db: db, logger: logger)
        }
        try await publishStatus(accountId: accountId, row: &row, now: date)
    }

    private func fetch(accountId: Int64, login: LibreCredentials, row: inout Row, now: Date) async {
        do {
            let graph = try await source.graph(for: login)
            let readings = ([graph.latest].compactMap(\.self) + graph.history).map {
                Reading(t: Int64($0.timestamp.timeIntervalSince1970.rounded()), v: $0.value, trend: Int16($0.trend.apiValue))
            }.filter { Readings.plausibleValues.contains($0.v) }
            try await db.withTransaction(logger: logger) { connection in
                _ = try await Readings.store(readings, accountId: accountId, on: connection, logger: self.logger)
            }
            row.sensorActivation = graph.sensorActivation
            row.lastGraphAt = now
            row.failures = 0
            row.retryAt = nil
            row.lastError = nil
        } catch {
            row.failures += 1
            switch error {
            case LibreLinkUpError.authenticationFailed, LibreLinkUpError.termsNotAccepted:
                // Repeated bad sign-ins can lock the LibreLinkUp account, which the apps use too.
                row.retryAt = now.addingTimeInterval(Self.signInRetry)
                row.lastError = Self.signInFailed
            case LibreLinkUpError.rateLimited:
                row.retryAt = now.addingTimeInterval(min(60 * pow(2, Double(row.failures - 1)), 15 * 60))
                row.lastError = "LibreLinkUp is limiting requests"
            default:
                row.lastError = "LibreLinkUp did not answer"
            }
            logger.warning("librelinkup fetch failed", metadata: ["account": "\(accountId)", "error": "\(error)"])
        }
    }

    private func evaluate(
        accountId: Int64, row: Row, devices: [PushDevice], sender: PushSender, now: Date
    ) async throws -> (AlertState, [(PushResult, PushDevice)]) {
        let data = AccountData(db: db, accountId: accountId, logger: logger)
        let settings = try await data.settings()
        // Stored times are whole seconds, and LibreLinkUp's clock may run a little ahead of ours.
        let span = now.addingTimeInterval(-Self.historySpan)...now.addingTimeInterval(60)
        let history = try await data.history(in: span, glooko: try await data.glooko())
        let meals = try await data.meals(in: span.lowerBound...now.addingTimeInterval(4 * 3600))
        let forecast = forecastFromHistory(history, meals: meals, sensorActivation: row.sensorActivation, settings: settings, now: now)
        let decision = alertDecision(
            latest: history.readings(in: span).last,
            sensorActivation: row.sensorActivation,
            forecast: forecast,
            settings: settings,
            state: row.state,
            now: now
        )
        var undelivered: Set<String> = []
        var results: [(PushResult, PushDevice)] = []
        for notification in decision.notifications {
            let message = Self.message(for: notification, criticalAlerts: criticalAlerts)
            var delivered = false
            for device in devices {
                let result = await sender.send(message, to: device)
                results.append((result, device))
                if result == .delivered { delivered = true }
            }
            if !delivered { undelivered.insert(notification.family) }
        }
        return (Self.settled(decision, previous: row.state, undelivered: undelivered), results)
    }

    /// A notification no device took is not counted as sent, so the next run tries it again.
    static func settled(_ decision: AlertDecision, previous: AlertState, undelivered: Set<String>) -> AlertState {
        var state = decision.state
        for family in undelivered { state.entries[family] = previous.entries[family] }
        return state
    }

    /// The same interruption rule as the apps' local alerts: lows, falling fast and urgent highs break through Focus.
    static func message(for notification: AlertNotification, criticalAlerts: Bool) -> PushMessage {
        let isLow = [GlucoseAlertFamily.low, ForecastAlertFamily.low, ForecastAlertFamily.fallingFast].contains(notification.family)
        let level: PushMessage.Level
        if criticalAlerts, notification.isUrgent, notification.family == GlucoseAlertFamily.low {
            level = .critical
        } else if notification.isUrgent || isLow {
            level = .timeSensitive
        } else {
            level = .active
        }
        return PushMessage(title: notification.title, body: notification.body, family: notification.family, level: level)
    }

    // MARK: Status for the apps

    /// Only devices whose last push got through are listed, so a device Apple stopped accepting alerts on its own.
    static func status(
        _ row: Row, devices: [PushDevices.Health], hasSender: Bool, now: Date
    ) -> (state: String, message: String?, devices: [String]) {
        let reachable = devices.filter { $0.lastError == nil }.map(\.reference).sorted()
        if !hasSender { return ("noPush", "Push is not set up on the server", []) }
        guard let lastGraphAt = row.lastGraphAt, now.timeIntervalSince(lastGraphAt) < failingAfter else {
            if row.lastError == signInFailed { return ("signInFailed", row.lastError, reachable) }
            return ("failing", row.lastError ?? "No glucose from LibreLinkUp yet", reachable)
        }
        if let failed = devices.first(where: { $0.lastError != nil }), reachable.isEmpty {
            return ("failing", "Pushes are not getting through: \(failed.lastError ?? "")", [])
        }
        return ("ok", nil, reachable)
    }

    private func publishStatus(accountId: Int64, row: inout Row, now: Date) async throws {
        let status = Self.status(
            row, devices: try await PushDevices.health(accountId: accountId, db: db, logger: logger), hasSender: sender != nil, now: now
        )
        let references = status.devices
        var fingerprintPayload: [String: JSONValue] = ["state": .string(status.state), "devices": .array(references.map(JSONValue.string))]
        if let message = status.message { fingerprintPayload["message"] = .string(message) }
        let fingerprint = GlookoItems.fingerprint(fingerprintPayload)
        if fingerprint == row.statusFingerprint, let written = row.statusWrittenAt, now.timeIntervalSince(written) < Self.heartbeat { return }
        var payload = fingerprintPayload
        payload["checkedAt"] = .string(Timestamps.format(now))
        var batch = RecordBatch()
        try batch.append(kind: Self.statusKind, id: "status", updatedAt: now, deleted: false, payload: .object(payload))
        row.statusFingerprint = fingerprint
        row.statusWrittenAt = now
        let saved = row
        try await db.withTransaction(logger: logger) { connection in
            try await Records.store(batch, accountId: accountId, on: connection, logger: self.logger, serverWrite: true)
            try await self.save(accountId, saved, on: connection)
        }
    }

    // MARK: Storage

    private func load(_ accountId: Int64) async throws -> Row? {
        let rows = try await db.query(
            """
            SELECT state::text, sensor_activation, last_graph_at, failures, retry_at, last_error, status_fingerprint, status_written_at
            FROM alert_state WHERE account_id = \(accountId)
            """,
            logger: logger
        )
        for try await (state, activation, lastGraphAt, failures, retryAt, lastError, fingerprint, writtenAt) in rows.decode(
            (String, Date?, Date?, Int32, Date?, String?, String?, Date?).self
        ) {
            return Row(
                state: (try? JSONDecoder().decode(AlertState.self, from: Data(state.utf8))) ?? AlertState(),
                sensorActivation: activation, lastGraphAt: lastGraphAt, failures: Int(failures), retryAt: retryAt,
                lastError: lastError, statusFingerprint: fingerprint, statusWrittenAt: writtenAt
            )
        }
        return nil
    }

    private func save(_ accountId: Int64, _ row: Row, on connection: PostgresConnection? = nil) async throws {
        let state = String(decoding: try JSONEncoder().encode(row.state), as: UTF8.self)
        let query: PostgresQuery = """
            INSERT INTO alert_state (account_id, state, sensor_activation, last_graph_at, failures, retry_at, last_error, status_fingerprint, status_written_at)
            VALUES (\(accountId), \(state)::jsonb, \(row.sensorActivation), \(row.lastGraphAt), \(Int32(row.failures)), \(row.retryAt), \(row.lastError), \(row.statusFingerprint), \(row.statusWrittenAt))
            ON CONFLICT (account_id) DO UPDATE SET state = excluded.state, sensor_activation = excluded.sensor_activation,
                last_graph_at = excluded.last_graph_at, failures = excluded.failures, retry_at = excluded.retry_at, last_error = excluded.last_error,
                status_fingerprint = excluded.status_fingerprint, status_written_at = excluded.status_written_at
            """
        if let connection { try await connection.query(query, logger: logger) } else { try await db.query(query, logger: logger) }
    }
}
