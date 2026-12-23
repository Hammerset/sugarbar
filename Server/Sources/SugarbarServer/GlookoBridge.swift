import AsyncHTTPClient
import Foundation
import Logging
import PostgresNIO
import ServiceLifecycle
import SugarbarCore

public struct GlookoBridgeConfiguration: Sendable {
    public var credentialsFile: String?
    public var signInURL: URL
    public var tick: Duration
    /// How often to read Glooko for imports and pen doses.
    public var readInterval: TimeInterval

    public init(credentialsFile: String?, signInURL: URL = glookoSignInURL, tick: Duration = .seconds(5), readInterval: TimeInterval = 300) {
        self.credentialsFile = credentialsFile
        self.signInURL = signInURL
        self.tick = tick
        self.readInterval = readInterval
    }
}

/// The single writer to Glooko. It follows the `records` sequence, pushes eaten Meals, manual Doses
/// and Doses Sugarbar scanned from a pen, removes a pushed Dose once the same Dose is in Glooko from
/// the pen or the Glooko app, and imports carbs entered in the Glooko app as Meals. Every Sugarbar record maps to one Glooko entry through `glooko_links`,
/// whose row (and Glooko guid) exists before the first write, so a retry can only overwrite it.
actor GlookoBridge: Service {
    static let settingsKind = "glookoSettings"
    static let statusKind = "glookoStatus"
    static let summaryKind = "glookoBridge"
    static let matchTolerance: TimeInterval = 20 * 60
    /// Both copies of a pen Dose take their time from the pen's clock.
    static let penMatchTolerance: TimeInterval = scannedDoseMatchTolerance
    static let removalLookback: TimeInterval = 3 * 86400
    /// The Glooko app can read a pen weeks after Sugarbar did, so once a day, and as soon as it turns out
    /// to have been read, scanned Doses this old are looked for too.
    static let penRemovalLookback: TimeInterval = 90 * 86400
    static let deepLookInterval: TimeInterval = 86400
    static let signInRetry: TimeInterval = 30 * 60
    static let echoTolerance: TimeInterval = 60
    static let lock: Int32 = 3
    /// Transient Glooko failures in a row (one per run) before the apps hear of them and runs back off.
    static let quietFailures = 6

    private let db: PostgresClient
    private let logger: Logger
    private let configuration: GlookoBridgeConfiguration
    private let http: HTTPClient
    private let now: @Sendable () -> Date
    private var clients: [Int64: (credentials: GlookoCredentials, client: GlookoClient)] = [:]
    private var lastRead: [Int64: Date] = [:]
    private var lastDeepLook: [Int64: Date] = [:]

    init(db: PostgresClient, configuration: GlookoBridgeConfiguration, http: HTTPClient, logger: Logger, now: @escaping @Sendable () -> Date = Date.init) {
        self.db = db
        self.configuration = configuration
        self.http = http
        self.logger = logger
        self.now = now
    }

    func run() async throws {
        // Services start alongside `beforeServerStarts`, so the tables may not exist yet.
        try await Migrations.run(on: db, logger: logger)
        while !Task.isCancelled && !Task.isShuttingDownGracefully {
            do {
                try await tick()
            } catch {
                logger.error("glooko bridge tick failed", metadata: ["error.type": "\(type(of: error))"])
            }
            let tick = configuration.tick
            try? await cancelWhenGracefulShutdown { try await Task.sleep(for: tick) }
        }
        try? await http.shutdown()
    }

    // MARK: Accounts

    private struct Account {
        let id: Int64
        let name: String
        let enabled: Bool
        let timeZone: TimeZone
        let settingsUpdatedAt: Date?
        let settingsSeq: Int64?
        var state: State?
    }

    struct State {
        var recordsCursor: Int64
        var pushFrom: Date
        var feed: GlookoFeedCursor
        var pausedReason: String?
        /// The `glookoSettings` version in force when sending was paused; a newer one resumes it.
        var pausedSettingsAt: Date?
        var retryAt: Date?
        var failures: Int
        var summaryFingerprint: String?

        /// Whether the last cycle found Send to Glooko off.
        var wasOff: Bool { summaryFingerprint == GlookoItems.fingerprint(["state": .string("off")]) }
    }

    struct Settings: Decodable {
        var enabled: Bool?
        var timeZone: String?
    }

    func tick(onlyAccount: Int64? = nil) async throws {
        var ids: [Int64] = []
        for try await id in try await db.query(
            """
            SELECT a.id FROM accounts a
            WHERE EXISTS (SELECT 1 FROM glooko_state s WHERE s.account_id = a.id)
                OR EXISTS (SELECT 1 FROM records r WHERE r.account_id = a.id AND r.kind = \(Self.settingsKind) AND r.id = 'default' AND NOT r.deleted)
            ORDER BY a.id
            """,
            logger: logger
        ).decode(Int64.self) where onlyAccount == nil || id == onlyAccount {
            ids.append(id)
        }
        for id in ids {
            // The lock lives as long as this transaction, so it is released even if the instance dies mid-cycle.
            try await db.withTransaction(logger: logger) { connection in
                guard try await Self.tryLock(accountId: id, on: connection, logger: self.logger),
                      var account = try await self.account(id),
                      account.enabled || account.state != nil || self.hasCredentials(account.name)
                else { return }
                if account.state == nil { account.state = try await self.createState(for: account) }
                try await self.process(&account)
            }
        }
    }

    private func hasCredentials(_ accountName: String) -> Bool {
        (try? configuration.credentialsFile.map(GlookoCredentialsFile.init(path:))?.load()[accountName]) != nil
    }

    /// One cycle per account at a time, across instances and overlapping ticks: whoever holds this
    /// may read and write the account's `glooko_state` and `glooko_links`.
    static func tryLock(accountId: Int64, on connection: PostgresConnection, logger: Logger) async throws -> Bool {
        for try await taken in try await connection.query(
            "SELECT pg_try_advisory_xact_lock(\(lock), \(Int32(truncatingIfNeeded: accountId)))", logger: logger
        ).decode(Bool.self) {
            return taken
        }
        return false
    }

    /// For admin commands: waits for a running cycle to end and keeps the bridge off the account until the transaction ends.
    static func waitForLock(accountId: Int64, on connection: PostgresConnection, logger: Logger) async throws {
        try await connection.query("SET LOCAL lock_timeout = '120s'", logger: logger)
        do {
            try await connection.query("SELECT pg_advisory_xact_lock(\(lock), \(Int32(truncatingIfNeeded: accountId)))", logger: logger)
        } catch {
            throw ConfigurationError.invalid("the Glooko bridge is busy with this account; try again in a minute")
        }
    }

    private func account(_ id: Int64) async throws -> Account? {
        let rows = try await db.query(
            """
            SELECT a.name, r.payload::text, r.updated_at, r.seq
            FROM accounts a
            LEFT JOIN records r ON r.account_id = a.id AND r.kind = \(Self.settingsKind) AND r.id = 'default' AND NOT r.deleted
            WHERE a.id = \(id)
            """,
            logger: logger
        )
        for try await (name, payload, updatedAt, seq) in rows.decode((String, String?, Date?, Int64?).self) {
            let settings = payload.flatMap { try? JSONDecoder().decode(Settings.self, from: Data($0.utf8)) }
            return Account(
                id: id,
                name: name,
                enabled: settings?.enabled ?? false,
                timeZone: settings?.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current,
                settingsUpdatedAt: updatedAt,
                settingsSeq: seq,
                state: try await loadState(id)
            )
        }
        return nil
    }

    /// From the first time it is switched on, the bridge sends what changes from then on, and
    /// imports carbs entered in Glooko from then on: older entries already live in both places.
    private func createState(for account: Account) async throws -> State {
        let date = now()
        var cursor: Int64 = 0
        for try await seq in try await db.query("SELECT coalesce(max(seq), 0) FROM records WHERE account_id = \(account.id)", logger: logger).decode(Int64.self) {
            cursor = seq
        }
        let state = State(recordsCursor: cursor, pushFrom: date.addingTimeInterval(-86400), feed: .starting(at: date), failures: 0)
        try await db.query(
            """
            INSERT INTO glooko_state (account_id, records_cursor, push_from, feed_updated_at, feed_guid)
            VALUES (\(account.id), \(state.recordsCursor), \(state.pushFrom), \(state.feed.updatedAt), \(state.feed.guid))
            ON CONFLICT (account_id) DO NOTHING
            """,
            logger: logger
        )
        return try await loadState(account.id) ?? state
    }

    private func loadState(_ accountId: Int64) async throws -> State? {
        let rows = try await db.query(
            """
            SELECT records_cursor, push_from, feed_updated_at, feed_guid, paused_reason, paused_settings_at, retry_at, failures, summary_fingerprint
            FROM glooko_state WHERE account_id = \(accountId)
            """,
            logger: logger
        )
        for try await (cursor, pushFrom, feedAt, feedGuid, pausedReason, pausedSettingsAt, retryAt, failures, summary) in rows.decode(
            (Int64, Date, String, String, String?, Date?, Date?, Int32, String?).self
        ) {
            return State(
                recordsCursor: cursor, pushFrom: pushFrom, feed: GlookoFeedCursor(updatedAt: feedAt, guid: feedGuid),
                pausedReason: pausedReason, pausedSettingsAt: pausedSettingsAt, retryAt: retryAt, failures: Int(failures), summaryFingerprint: summary
            )
        }
        return nil
    }

    private func saveState(_ accountId: Int64, _ state: State, on connection: PostgresConnection? = nil) async throws {
        let query: PostgresQuery = """
            UPDATE glooko_state SET records_cursor = \(state.recordsCursor), push_from = \(state.pushFrom),
                feed_updated_at = \(state.feed.updatedAt), feed_guid = \(state.feed.guid),
                paused_reason = \(state.pausedReason), paused_settings_at = \(state.pausedSettingsAt), retry_at = \(state.retryAt),
                failures = \(Int32(state.failures)), summary_fingerprint = \(state.summaryFingerprint)
            WHERE account_id = \(accountId)
            """
        if let connection { try await connection.query(query, logger: logger) } else { try await db.query(query, logger: logger) }
    }

    private func process(_ account: inout Account) async throws {
        guard var state = account.state else { return }
        let wallClock = GlookoWallClock(timeZone: account.timeZone)
        if state.pausedReason != nil, let changed = account.settingsUpdatedAt,
           abs(changed.timeIntervalSince(state.pausedSettingsAt ?? .distantPast)) > 0.001 {
            state.pausedReason = nil
            state.pausedSettingsAt = nil
            state.failures = 0
            state.retryAt = nil
        }
        try await followRecords(account, &state, wallClock: wallClock)

        let credentials: GlookoCredentials?
        do {
            credentials = try configuration.credentialsFile.map(GlookoCredentialsFile.init(path:))?.load()[account.name]
        } catch {
            return try await finish(account.id, &state, summary: account.enabled ? ("noLogin", "The Glooko login file on the server cannot be read") : ("off", nil))
        }
        guard let credentials else {
            return try await finish(account.id, &state, summary: account.enabled ? ("noLogin", "Set the Glooko login on the server: sugarbar-server set-glooko \(account.name) <email>") : ("off", nil))
        }
        if account.enabled, let reason = state.pausedReason {
            return try await finish(account.id, &state, summary: ("paused", reason))
        }
        if let retryAt = state.retryAt, retryAt > now() { return try await saveState(account.id, state) }

        let client = client(for: account.id, credentials: credentials)
        // With sending off the summary stays "off" whatever happens: `wasOff` depends on it.
        var summary: (String, String?)? = account.enabled ? ("ok", nil) : ("off", nil)
        do {
            let readDue = lastRead[account.id].map { now().timeIntervalSince($0) >= configuration.readInterval } ?? true
            if account.enabled {
                // A Dose is checked against Glooko before its first write, so one already there is never doubled.
                if try await hasUnsentDose(account.id) || readDue {
                    let deepLookDue = lastDeepLook[account.id].map { now().timeIntervalSince($0) >= Self.deepLookInterval } ?? true
                    let penWasRead = try await removeSuperseded(account.id, client: client, wallClock: wallClock, deep: deepLookDue)
                    if penWasRead && !deepLookDue {
                        _ = try await removeSuperseded(account.id, client: client, wallClock: wallClock, deep: true)
                    }
                    if penWasRead || deepLookDue { lastDeepLook[account.id] = now() }
                }
                try await push(account.id, client: client, wallClock: wallClock)
            }
            if readDue {
                try await importFoods(account.id, &state, client: client, wallClock: wallClock)
                try await GlookoHistoryImport(accountId: account.id, db: db, logger: logger, client: client, wallClock: wallClock, now: now()).run()
                lastRead[account.id] = now()
            }
            state.failures = 0
            state.retryAt = nil
        } catch let error as GlookoError {
            logger.warning("glooko bridge", metadata: ["account": "\(account.id)", "error": "\(error.message)"])
            switch error {
            case .signInFailed:
                clients[account.id] = nil
                state.retryAt = now().addingTimeInterval(Self.signInRetry)
                if account.enabled { summary = ("signInFailed", error.message) }
            case .transient:
                // Glooko often answers 5xx for a while; the next run re-reads what this one missed.
                state.failures += 1
                if state.failures > Self.quietFailures {
                    state.retryAt = now().addingTimeInterval(Self.backoff(attempts: state.failures - Self.quietFailures))
                    if account.enabled { summary = ("retrying", error.message) }
                } else {
                    summary = nil
                }
            case .refused, .unexpected, .sessionExpired, .rejected:
                if account.enabled {
                    state.pausedReason = error.message + ". Sending is paused; switch Send to Glooko off and on to try again."
                    state.pausedSettingsAt = account.settingsUpdatedAt
                    summary = ("paused", state.pausedReason)
                } else {
                    state.failures += 1
                    state.retryAt = now().addingTimeInterval(Self.backoff(attempts: state.failures))
                }
            }
        }
        guard let summary else { return try await saveState(account.id, state) }
        try await finish(account.id, &state, summary: summary)
    }

    private func finish(_ accountId: Int64, _ state: inout State, summary: (state: String, message: String?)) async throws {
        var payload: [String: JSONValue] = ["state": .string(summary.state)]
        if let message = summary.message { payload["message"] = .string(message) }
        let fingerprint = GlookoItems.fingerprint(payload)
        guard fingerprint != state.summaryFingerprint else { return try await saveState(accountId, state) }
        state.summaryFingerprint = fingerprint
        var batch = RecordBatch()
        try batch.append(kind: Self.summaryKind, id: "status", updatedAt: now(), deleted: false, payload: .object(payload))
        let saved = state
        try await db.withTransaction(logger: logger) { connection in
            try await Records.store(batch, accountId: accountId, on: connection, logger: self.logger, serverWrite: true)
            try await self.saveState(accountId, saved, on: connection)
        }
    }

    private func client(for accountId: Int64, credentials: GlookoCredentials) -> GlookoClient {
        if let cached = clients[accountId], cached.credentials == credentials { return cached.client }
        let client = GlookoClient(credentials: credentials, signInURL: configuration.signInURL, http: http)
        clients[accountId] = (credentials, client)
        return client
    }

    static func backoff(attempts: Int) -> TimeInterval {
        min(30 * pow(2, Double(max(0, attempts - 1))), 3600)
    }

    // MARK: Following Sugarbar's records

    private func followRecords(_ account: Account, _ state: inout State, wallClock: GlookoWallClock) async throws {
        let accountId = account.id
        let enabled = account.enabled, settingsSeq = account.settingsSeq, wasOff = state.wasOff
        while true {
            let rows = try await db.query(
                """
                SELECT seq, kind, id, deleted, payload::text FROM records
                WHERE account_id = \(accountId) AND seq > \(state.recordsCursor) AND kind IN ('meal', 'manualDose', 'penDose')
                ORDER BY seq LIMIT 200
                """,
                logger: logger
            )
            var changes: [(seq: Int64, kind: String, id: String, payload: JSONValue?)] = []
            for try await (seq, kind, id, deleted, payload) in rows.decode((Int64, String, String, Bool, String).self) {
                changes.append((seq, kind, id, deleted ? nil : try? JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8))))
            }
            guard let last = changes.last?.seq else { return }
            state.recordsCursor = last
            let saved = state
            try await db.withTransaction(logger: logger) { connection in
                var statuses = RecordBatch()
                for change in changes {
                    var link = try await self.link(accountId, sourceKind: change.kind, sourceId: change.id, on: connection)
                    let guid = link?.guid ?? GlookoItems.guid(for: change.kind, id: change.id)
                    let wanted = GlookoItems.item(
                        sourceKind: change.kind, payload: change.payload, guid: guid,
                        mealGuid: link?.desired.fields["mealGuid"]?.stringValue, wallClock: wallClock
                    )
                    let isNew = link == nil
                    if isNew {
                        guard let wanted, wanted.eventAt >= saved.pushFrom else { continue }
                        link = GlookoLink(sourceKind: change.kind, sourceId: change.id, guid: guid, origin: "sugarbar", desired: wanted, eventAt: wanted.eventAt)
                        // The settings record holds only its latest version: older changes are judged by what the last cycle saw.
                        let sendingWasOn = settingsSeq.map { change.seq < $0 } == true ? !wasOff : enabled
                        if !sendingWasOn { link?.status = GlookoLink.skipped }
                    }
                    guard var current = link else { continue }
                    let next = current.removalReason != nil ? current.desired.deleted() : (wanted ?? current.desired.deleted())
                    if !isNew && next.fingerprint == current.desiredFingerprint { continue }
                    current.desired = next
                    current.eventAt = next.eventAt
                    if current.status == GlookoLink.skipped {
                        current.desiredFingerprint = next.fingerprint
                        current.pushedFingerprint = next.fingerprint
                        try await self.save(accountId, &current, statuses: &statuses, on: connection)
                        continue
                    }
                    current.markDirty(at: self.now())
                    if !current.isDirty { current.status = next.isDeleted ? (current.removalReason != nil ? "removed" : "deleted") : "sent" }
                    try await self.save(accountId, &current, statuses: &statuses, on: connection)
                }
                try await Records.store(statuses, accountId: accountId, on: connection, logger: self.logger, serverWrite: true)
                try await self.saveState(accountId, saved, on: connection)
            }
        }
    }

    // MARK: Pushing

    private func push(_ accountId: Int64, client: GlookoClient, wallClock: GlookoWallClock) async throws {
        for _ in 0..<50 {
            let due = try await links(
                """
                WHERE account_id = \(accountId) AND desired_fingerprint IS DISTINCT FROM pushed_fingerprint
                    AND status <> 'failed' AND next_attempt_at <= \(now())
                ORDER BY next_attempt_at, source_id LIMIT 50
                """
            )
            guard !due.isEmpty else { return }
            for var link in due {
                if link.desired.isDeleted && !link.written {
                    link.pushedFingerprint = link.desiredFingerprint
                    link.status = link.removalReason != nil ? "removed" : "deleted"
                    try await saveAndPublish(accountId, &link)
                    continue
                }
                let firstWrite = !link.written
                if firstWrite {
                    link.written = true
                    try await saveAndPublish(accountId, &link)
                }
                let fingerprint = link.desiredFingerprint
                // Glooko's own meal entry is left as the Glooko app made it.
                let mealRecord = link.collection == "foods" && link.origin == "sugarbar"
                    ? GlookoItems.mealRecord(for: link.desired, wallClock: wallClock, now: now()) : nil
                do {
                    if let mealRecord, !link.desired.isDeleted { try await client.put(collection: "meals", items: [mealRecord]) }
                    try await client.put(collection: link.collection, items: [GlookoItems.wire(link.desired, now: now())])
                    if let mealRecord, link.desired.isDeleted { try await client.put(collection: "meals", items: [mealRecord]) }
                } catch let error as GlookoError {
                    link.lastError = error.message
                    link.attempts += 1
                    if case .rejected = error {
                        link.status = "failed"
                        // A 422 stores nothing, so an entry first tried now has no Glooko copy to delete later.
                        if firstWrite { link.written = false }
                        try await saveAndPublish(accountId, &link)
                        continue
                    }
                    link.nextAttemptAt = now().addingTimeInterval(Self.backoff(attempts: link.attempts))
                    try await saveAndPublish(accountId, &link)
                    throw error
                }
                link.pushedFingerprint = fingerprint
                link.attempts = 0
                link.lastError = nil
                link.status = link.desired.isDeleted ? (link.removalReason != nil ? "removed" : "deleted") : "sent"
                if link.collection == "insulins", !link.desired.isDeleted {
                    link.addEcho()
                }
                // The feed hands this write back; it must not read as an edit made in the Glooko app.
                if link.origin == "glooko", link.sourceKind == GlookoItems.mealKind {
                    link.remoteFingerprint = GlookoItems.remoteFingerprint(link.desired)
                }
                try await saveAndPublish(accountId, &link)
            }
        }
    }

    /// Queues named Meals and Doses for sending again, including ones older than `push_from`
    /// or that Glooko rejected. Returns one line per id.
    static func resend(accountId: Int64, sourceIds: [String], on connection: PostgresConnection, logger: Logger, now: Date = Date()) async throws -> [String] {
        var timeZone = TimeZone.current
        for try await payload in try await connection.query(
            "SELECT payload::text FROM records WHERE account_id = \(accountId) AND kind = \(settingsKind) AND id = 'default' AND NOT deleted",
            logger: logger
        ).decode(String.self) {
            if let identifier = (try? JSONDecoder().decode(Settings.self, from: Data(payload.utf8)))?.timeZone, let zone = TimeZone(identifier: identifier) {
                timeZone = zone
            }
        }
        let wallClock = GlookoWallClock(timeZone: timeZone)
        var lines: [String] = []
        for sourceId in sourceIds {
            var record: (kind: String, payload: String)?
            for try await row in try await connection.query(
                "SELECT kind, payload::text FROM records WHERE account_id = \(accountId) AND id = \(sourceId) AND kind IN ('meal', 'manualDose', 'penDose') AND NOT deleted",
                logger: logger
            ).decode((String, String).self) {
                record = row
            }
            guard let record else { throw ConfigurationError.invalid("no Meal, manual Dose or scanned Dose with id \(sourceId)") }
            let existing = try await GlookoLink.select(
                "WHERE account_id = \(accountId) AND source_kind = \(record.kind) AND source_id = \(sourceId)",
                on: connection, logger: logger
            ).first
            let guid = existing?.guid ?? GlookoItems.guid(for: record.kind, id: sourceId)
            guard let item = GlookoItems.item(
                sourceKind: record.kind, payload: try? JSONDecoder().decode(JSONValue.self, from: Data(record.payload.utf8)), guid: guid,
                mealGuid: existing?.desired.fields["mealGuid"]?.stringValue, wallClock: wallClock
            ) else { throw ConfigurationError.invalid("\(sourceId) is not something Sugarbar sends to Glooko") }
            guard existing?.removalReason == nil else { throw ConfigurationError.invalid("\(sourceId) was removed: \(existing?.removalReason ?? "")") }
            var link = existing ?? GlookoLink(sourceKind: record.kind, sourceId: sourceId, guid: guid, origin: "sugarbar", desired: item, eventAt: item.eventAt)
            link.desired = item
            link.desiredFingerprint = item.fingerprint
            link.eventAt = item.eventAt
            link.pushedFingerprint = nil
            link.status = "pending"
            link.attempts = 0
            link.lastError = nil
            link.nextAttemptAt = now
            try await link.upsert(accountId: accountId, on: connection, logger: logger)
            lines.append("\(sourceId)\t\(wallClock.format(item.eventAt))\tqueued")
        }
        return lines
    }

    // MARK: Better copies superseding what the bridge wrote

    private func hasUnsentDose(_ accountId: Int64) async throws -> Bool {
        for try await found in try await db.query(
            """
            SELECT EXISTS (
                SELECT 1 FROM glooko_links
                WHERE account_id = \(accountId) AND source_kind IN ('manualDose', 'penDose') AND NOT written AND removal_reason IS NULL
                    AND (desired->>'softDeleted')::boolean = false AND desired_fingerprint IS DISTINCT FROM pushed_fingerprint
                    AND status <> 'failed' AND (source_kind = 'penDose' OR event_at > \(now().addingTimeInterval(-Self.removalLookback)))
            )
            """,
            logger: logger
        ).decode(Bool.self) {
            return found
        }
        return false
    }

    private struct GraphDose {
        let key: String
        let kind: String
        let units: Double
        let at: Date
        let isFromPen: Bool

        func matches(_ link: GlookoLink) -> Bool {
            guard let units = link.desired.fields["value"]?.doubleValue else { return false }
            return link.desired.fields["insulinType"]?.stringValue == kind && abs(units - self.units) < 0.01
        }
    }

    /// Same rules as the apps' `reconcileDoses`. A scanned pen Dose gives way to Glooko's own copy from the
    /// pen, or to one typed into the Glooko app. A manual Dose gives way to the scanned Dose or the Glooko
    /// dose closest to it, each used once. The bridge's own entries, which the graph returns without an id, never count.
    /// Returns whether Glooko turned out to have read a pen whose Doses the bridge had already written.
    private func removeSuperseded(_ accountId: Int64, client: GlookoClient, wallClock: GlookoWallClock, deep: Bool) async throws -> Bool {
        try await restoreManualDoses(accountId, wallClock: wallClock)
        let date = now()
        let recent = date.addingTimeInterval(-Self.removalLookback)
        let penCutoff = deep ? date.addingTimeInterval(-Self.penRemovalLookback) : recent
        let all = try await links(
            """
            WHERE account_id = \(accountId) AND source_kind IN ('manualDose', 'penDose')
                AND (NOT written OR event_at > \(date.addingTimeInterval(-Self.penRemovalLookback - 86400)))
            """
        )
        let isLive = { (link: GlookoLink) in
            link.origin == "sugarbar" && link.removalReason == nil && !link.desired.isDeleted && link.status != GlookoLink.skipped
        }
        var scans = all.filter { $0.sourceKind == GlookoItems.penDoseKind }
        let scansToCheck = scans.indices.filter { isLive(scans[$0]) && (scans[$0].eventAt > penCutoff || !scans[$0].written) }
        let manual = all.filter { $0.sourceKind == GlookoItems.manualDoseKind }
        let liveManual = manual.filter(isLive)
        let times = scansToCheck.map { scans[$0].eventAt } + liveManual.map(\.eventAt).filter { $0 > recent }
        guard !times.isEmpty else { return false }

        var doses: [GraphDose] = []
        var seen: Set<String> = []
        for window in Self.windows(around: times) {
            let graph = try await client.graphInsulin(from: wallClock.format(window.lowerBound), to: wallClock.format(window.upperBound))
            for (kind, series) in [("bolus", graph.bolus), ("basal", graph.basal)] {
                var fetched: Set<String> = []
                for dose in series {
                    guard let units = dose.value, let timestamp = dose.timestamp, let at = wallClock.parse(timestamp) else { continue }
                    let key = "\(kind)|\(timestamp)|\(units)"
                    // Two windows can share an entry; two entries in one window are two doses.
                    guard !seen.contains(key) else { continue }
                    fetched.insert(key)
                    doses.append(GraphDose(key: key, kind: kind, units: units, at: at, isFromPen: dose.isFromPen))
                }
                seen.formUnion(fetched)
            }
        }
        let own = Self.ownEntries(among: doses, links: all, timeZone: wallClock.timeZone)
        let others = doses.enumerated().filter { !own.contains($0.offset) }.map(\.element)

        let usedByScans = Set(scans.compactMap(\.supersededBy))
        var candidates: [(left: String, right: String, gap: TimeInterval)] = []
        for index in scansToCheck {
            for (doseIndex, dose) in others.enumerated() where dose.matches(scans[index]) && !usedByScans.contains(dose.key) {
                let gap = glookoGap(scans[index].eventAt, dose.at, timeZone: wallClock.timeZone)
                if gap <= (dose.isFromPen ? Self.penMatchTolerance : Self.matchTolerance) { candidates.append(("\(index)", "\(doseIndex)", gap)) }
            }
        }
        var penWasRead = false
        for (index, doseIndex) in closestPairs(candidates).map({ (Int($0.key)!, Int($0.value)!) }) {
            let dose = others[doseIndex]
            penWasRead = penWasRead || (dose.isFromPen && scans[index].written)
            try await supersede(accountId, &scans[index], by: dose.key, reason: Self.reason(dose, wallClock: wallClock))
        }

        // One Glooko dose or scanned Dose stands for one manual Dose. A scanned Dose is the same injection as the Glooko dose it gave way to.
        let usedByManual = Set(manual.compactMap(\.supersededBy))
        let used = usedByManual.union(scans.compactMap(\.supersededBy))
        enum Better { case scan(GlookoLink), glooko(GraphDose) }
        let better: [(at: Date, matches: (GlookoLink) -> Bool, copy: Better)] = scans
            .filter { scan in
                (scan.removalReason != nil || isLive(scan)) && !usedByManual.contains("penDose/\(scan.sourceId)")
                    && !(scan.supersededBy.map(usedByManual.contains) ?? false)
            }
            .map { scan in
                (scan.eventAt, { link in
                    guard let units = link.desired.fields["value"]?.doubleValue, let scanned = scan.desired.fields["value"]?.doubleValue else { return false }
                    return link.desired.fields["insulinType"] == scan.desired.fields["insulinType"] && abs(units - scanned) < 0.01
                }, .scan(scan))
            }
            + others.filter { !used.contains($0.key) }.map { dose in (dose.at, dose.matches, .glooko(dose)) }
        var pairs: [(link: Int, better: Int, gap: TimeInterval)] = []
        for (linkIndex, link) in liveManual.enumerated() {
            for (betterIndex, copy) in better.enumerated() {
                let gap = abs(copy.at.timeIntervalSince(link.eventAt))
                if gap <= Self.matchTolerance, copy.matches(link) { pairs.append((linkIndex, betterIndex, gap)) }
            }
        }
        var pairedLinks = Set<Int>(), pairedCopies = Set<Int>()
        for pair in pairs.sorted(by: { $0.gap < $1.gap }) where !pairedLinks.contains(pair.link) && !pairedCopies.contains(pair.better) {
            pairedLinks.insert(pair.link)
            pairedCopies.insert(pair.better)
            var link = liveManual[pair.link]
            switch better[pair.better].copy {
            case let .glooko(dose):
                try await supersede(accountId, &link, by: dose.key, reason: Self.reason(dose, wallClock: wallClock))
            case let .scan(scan):
                let units = scan.desired.fields["value"]?.doubleValue ?? 0
                let reason = "Pen dose of \(Self.formatUnits(units)) U at \(wallClock.clockTime(scan.eventAt)) was scanned in Sugarbar"
                try await supersede(accountId, &link, by: "penDose/\(scan.sourceId)", reason: reason)
            }
        }
        return penWasRead
    }

    private static func reason(_ dose: GraphDose, wallClock: GlookoWallClock) -> String {
        let what = "\(formatUnits(dose.units)) U at \(wallClock.clockTime(dose.at))"
        return dose.isFromPen ? "Pen dose of \(what) arrived in Glooko" : "Dose of \(what) was entered in Glooko"
    }

    private func supersede(_ accountId: Int64, _ link: inout GlookoLink, by key: String, reason: String) async throws {
        link.removalReason = reason
        link.supersededBy = key
        link.desired = link.desired.deleted()
        link.markDirty(at: now())
        try await saveAndPublish(accountId, &link)
    }

    /// A manual Dose counts again in the apps once the scanned Dose that replaced it is left out, so it goes back to Glooko too.
    private func restoreManualDoses(_ accountId: Int64, wallClock: GlookoWallClock) async throws {
        let replaced = try await links("WHERE account_id = \(accountId) AND source_kind = 'manualDose' AND superseded_by LIKE 'penDose/%'")
        for var link in replaced {
            let scanId = String(link.supersededBy!.dropFirst("penDose/".count))
            let scan = try await links("WHERE account_id = \(accountId) AND source_kind = 'penDose' AND source_id = \(scanId)").first
            if let scan, scan.removalReason != nil || !scan.desired.isDeleted { continue }
            var payload: JSONValue?
            for try await text in try await db.query(
                "SELECT payload::text FROM records WHERE account_id = \(accountId) AND kind = 'manualDose' AND id = \(link.sourceId) AND NOT deleted",
                logger: logger
            ).decode(String.self) {
                payload = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
            }
            guard let item = GlookoItems.item(sourceKind: link.sourceKind, payload: payload, guid: link.guid, mealGuid: nil, wallClock: wallClock) else { continue }
            link.removalReason = nil
            link.supersededBy = nil
            link.desired = item
            link.eventAt = item.eventAt
            link.markDirty(at: now())
            try await saveAndPublish(accountId, &link)
        }
    }

    /// Stretches of at most a week that cover every time with the matching tolerance around it, skipping empty days.
    static func windows(around times: [Date]) -> [ClosedRange<Date>] {
        var windows: [ClosedRange<Date>] = []
        // Wide enough for the hour a repeated clock time can be off.
        let margin = matchTolerance + 3600
        for time in times.sorted() {
            if let last = windows.last, time.timeIntervalSince(last.upperBound) < 86400, time.timeIntervalSince(last.lowerBound) < 7 * 86400 {
                windows[windows.count - 1] = last.lowerBound...max(last.upperBound, time.addingTimeInterval(margin))
            } else {
                windows.append(time.addingTimeInterval(-margin)...time.addingTimeInterval(margin))
            }
        }
        return windows
    }

    /// The graph entries that are the bridge's own writes. Every link that was ever written claims
    /// the one entry closest to a version it sent, also after that entry was deleted, so an entry is
    /// left over as someone else's only when Glooko holds more of them than the bridge wrote.
    private static func ownEntries(among doses: [GraphDose], links: [GlookoLink], timeZone: TimeZone) -> Set<Int> {
        var claims: [(link: Int, dose: Int, gap: TimeInterval)] = []
        for (linkIndex, link) in links.enumerated() where link.written {
            let versions = link.sentVersions
            for (doseIndex, dose) in doses.enumerated() where !dose.isFromPen {
                let gap = versions.filter { $0.kind == dose.kind && abs($0.units - dose.units) < 0.01 }
                    .map { glookoGap(Date(timeIntervalSince1970: $0.t), dose.at, timeZone: timeZone) }.min()
                if let gap, gap <= echoTolerance { claims.append((linkIndex, doseIndex, gap)) }
            }
        }
        var claiming = Set<Int>(), claimed = Set<Int>()
        for claim in claims.sorted(by: { $0.gap < $1.gap }) where !claiming.contains(claim.link) && !claimed.contains(claim.dose) {
            claiming.insert(claim.link)
            claimed.insert(claim.dose)
        }
        return claimed
    }

    static func formatUnits(_ units: Double) -> String {
        units == units.rounded() ? String(format: "%.0f", units) : String(format: "%.1f", units)
    }

    // MARK: Importing carbs entered in Glooko

    private func importFoods(_ accountId: Int64, _ state: inout State, client: GlookoClient, wallClock: GlookoWallClock) async throws {
        for _ in 0..<100 {
            let page = try await client.foods(after: state.feed)
            if let updatedAt = page.lastUpdatedAt, let guid = page.lastGuid {
                state.feed = GlookoFeedCursor(updatedAt: updatedAt, guid: guid)
            }
            let saved = state
            try await db.withTransaction(logger: logger) { connection in
                var batch = RecordBatch()
                for food in page.foods {
                    try await self.importFood(accountId, food, wallClock: wallClock, batch: &batch, on: connection)
                }
                try await Records.store(batch, accountId: accountId, on: connection, logger: self.logger, serverWrite: true)
                try await self.saveState(accountId, saved, on: connection)
            }
            if page.lastPage || page.foods.isEmpty { return }
        }
    }

    private func importFood(_ accountId: Int64, _ food: GlookoFood, wallClock: GlookoWallClock, batch: inout RecordBatch, on connection: PostgresConnection) async throws {
        let date = now()
        let remote = GlookoItems.remoteFingerprint(food)
        if var link = try await link(accountId, collection: "foods", guid: food.guid, on: connection) {
            // Sugarbar's own entries come back through the feed; Sugarbar stays their source.
            guard link.origin == "glooko", link.remoteFingerprint != remote else { return }
            if food.softDeleted == true {
                try batch.append(kind: GlookoItems.mealKind, id: link.sourceId, updatedAt: date, deleted: true, payload: .object([:]))
                link.desired = link.desired.deleted()
                link.status = "deleted"
            } else {
                // An edit made in Sugarbar that is still waiting to go out replaces Glooko's copy.
                guard !link.isDirty else { return }
                let stored = try await storedMeal(accountId, id: link.sourceId, on: connection)
                let payload = if let stored {
                    GlookoItems.merging(food, into: stored, sent: link.desired, wallClock: wallClock)
                } else {
                    UUID(uuidString: link.sourceId).flatMap { GlookoItems.mealPayload(id: $0, food: food, wallClock: wallClock) }
                }
                guard let payload,
                      let item = GlookoItems.item(sourceKind: GlookoItems.mealKind, payload: payload, guid: link.guid, mealGuid: link.desired.fields["mealGuid"]?.stringValue, wallClock: wallClock)
                else { return }
                if payload != stored {
                    try batch.append(kind: GlookoItems.mealKind, id: link.sourceId, updatedAt: date, deleted: false, payload: payload)
                    link.desired = item
                    link.eventAt = item.eventAt
                    link.status = "imported"
                }
            }
            link.remoteFingerprint = remote
            link.desiredFingerprint = link.desired.fingerprint
            link.pushedFingerprint = link.desiredFingerprint
            try await save(accountId, &link, statuses: &batch, on: connection)
            return
        }
        guard food.softDeleted != true else { return }
        let id = UUID()
        guard let payload = GlookoItems.mealPayload(id: id, food: food, wallClock: wallClock),
              let item = GlookoItems.item(sourceKind: GlookoItems.mealKind, payload: payload, guid: food.guid, mealGuid: food.mealGuid, wallClock: wallClock)
        else { return }
        try batch.append(kind: GlookoItems.mealKind, id: id.uuidString, updatedAt: date, deleted: false, payload: payload)
        var link = GlookoLink(sourceKind: GlookoItems.mealKind, sourceId: id.uuidString, guid: food.guid, origin: "glooko", desired: item, eventAt: item.eventAt)
        link.pushedFingerprint = link.desiredFingerprint
        link.remoteFingerprint = remote
        link.written = true
        link.status = "imported"
        try await save(accountId, &link, statuses: &batch, on: connection)
    }

    private func storedMeal(_ accountId: Int64, id: String, on connection: PostgresConnection) async throws -> JSONValue? {
        for try await payload in try await connection.query(
            "SELECT payload::text FROM records WHERE account_id = \(accountId) AND kind = \(GlookoItems.mealKind) AND id = \(id) AND NOT deleted",
            logger: logger
        ).decode(String.self) {
            return try? JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8))
        }
        return nil
    }

    // MARK: Link rows

    private func link(_ accountId: Int64, sourceKind: String, sourceId: String, on connection: PostgresConnection) async throws -> GlookoLink? {
        try await GlookoLink.select(
            "WHERE account_id = \(accountId) AND source_kind = \(sourceKind) AND source_id = \(sourceId)",
            on: connection, logger: logger
        ).first
    }

    private func link(_ accountId: Int64, collection: String, guid: String, on connection: PostgresConnection) async throws -> GlookoLink? {
        try await GlookoLink.select(
            "WHERE account_id = \(accountId) AND collection = \(collection) AND glooko_guid = \(guid)",
            on: connection, logger: logger
        ).first
    }

    private func links(_ condition: PostgresQuery) async throws -> [GlookoLink] {
        try await db.withConnection { connection in
            try await GlookoLink.select(condition, on: connection, logger: self.logger)
        }
    }

    private func saveAndPublish(_ accountId: Int64, _ link: inout GlookoLink) async throws {
        var copy = link
        try await db.withTransaction(logger: logger) { connection in
            var statuses = RecordBatch()
            try await self.save(accountId, &copy, statuses: &statuses, on: connection)
            try await Records.store(statuses, accountId: accountId, on: connection, logger: self.logger, serverWrite: true)
        }
        link = copy
    }

    /// Writes the link and, when what the apps should show changed, its `glookoStatus` record.
    private func save(_ accountId: Int64, _ link: inout GlookoLink, statuses: inout RecordBatch, on connection: PostgresConnection) async throws {
        let status = link.statusPayload
        let fingerprint = GlookoItems.fingerprint(status)
        if fingerprint != link.statusFingerprint {
            link.statusFingerprint = fingerprint
            try statuses.append(kind: Self.statusKind, id: "\(link.sourceKind)/\(link.sourceId)", updatedAt: now(), deleted: false, payload: .object(status))
        }
        try await link.upsert(accountId: accountId, on: connection, logger: logger)
    }
}

struct GlookoLink {
    /// Logged while Send to Glooko was off: the row stays so later edits are not sent either, until `resend`.
    static let skipped = "skipped"

    var sourceKind: String
    var sourceId: String
    var collection: String
    var guid: String
    var origin: String
    var desired: GlookoItem
    var desiredFingerprint: String
    var pushedFingerprint: String?
    var remoteFingerprint: String?
    var written = false
    var status = "pending"
    var lastError: String?
    var attempts = 0
    var nextAttemptAt = Date(timeIntervalSince1970: 0)
    var eventAt: Date
    var removalReason: String?
    var supersededBy: String?
    var echoes: [JSONValue] = []
    var statusFingerprint: String?

    init(sourceKind: String, sourceId: String, guid: String, origin: String, desired: GlookoItem, eventAt: Date) {
        self.sourceKind = sourceKind
        self.sourceId = sourceId
        self.collection = GlookoItems.collection(for: sourceKind)
        self.guid = guid
        self.origin = origin
        self.desired = desired
        self.desiredFingerprint = desired.fingerprint
        self.eventAt = eventAt
    }

    var isDirty: Bool { desiredFingerprint != pushedFingerprint }

    mutating func markDirty(at date: Date) {
        desiredFingerprint = desired.fingerprint
        guard isDirty else { return }
        status = "pending"
        attempts = 0
        lastError = nil
        nextAttemptAt = date
    }

    /// Every version written to Glooko, so the apps can tell a Glooko read of it from a real dose.
    mutating func addEcho() {
        guard let kind = desired.fields["insulinType"], let units = desired.fields["value"] else { return }
        let echo = JSONValue.object(["kind": kind, "units": units, "t": .int(Int64(eventAt.timeIntervalSince1970.rounded(.down)))])
        if !echoes.contains(echo) { echoes.append(echo) }
    }

    /// Every (kind, units, time) this link may have put in Glooko, including a write that was never confirmed.
    var sentVersions: [(kind: String, units: Double, t: TimeInterval)] {
        var versions = echoes.compactMap { echo -> (kind: String, units: Double, t: TimeInterval)? in
            guard case .object(let fields) = echo, let kind = fields["kind"]?.stringValue,
                  let units = fields["units"]?.doubleValue, let t = fields["t"]?.doubleValue
            else { return nil }
            return (kind, units, t)
        }
        if let kind = desired.fields["insulinType"]?.stringValue, let units = desired.fields["value"]?.doubleValue {
            versions.append((kind, units, eventAt.timeIntervalSince1970))
        }
        return versions
    }

    var statusPayload: [String: JSONValue] {
        let state: String = switch status {
        case "pending": "waiting"
        default: status
        }
        var payload: [String: JSONValue] = ["state": .string(state), "glookoId": .string(guid)]
        let message: String? = switch status {
        case "removed": removalReason
        case Self.skipped: "Logged while Send to Glooko was off"
        default: lastError
        }
        if let message { payload["message"] = .string(message) }
        // Apps from before pen scanning would drop a scanned Dose's only copy as an echo. Newer ones match the two themselves.
        if sourceKind == GlookoItems.manualDoseKind { payload["echoes"] = .array(echoes) }
        return payload
    }

    private struct Row: Decodable {
        let source_kind: String
        let source_id: String
        let glooko_guid: String
        let origin: String
        let desired: [String: JSONValue]
        let desired_fingerprint: String
        let pushed_fingerprint: String?
        let remote_fingerprint: String?
        let written: Bool
        let status: String
        let last_error: String?
        let attempts: Int
        let next_attempt_epoch: Double
        let event_epoch: Double
        let removal_reason: String?
        let superseded_by: String?
        let echoes: [JSONValue]
        let status_fingerprint: String?
    }

    static func select(_ condition: PostgresQuery, on connection: PostgresConnection, logger: Logger) async throws -> [GlookoLink] {
        let query = PostgresQuery(
            unsafeSQL: """
                SELECT row_to_json(l)::text FROM (
                    SELECT source_kind, source_id, glooko_guid, origin, desired, desired_fingerprint, pushed_fingerprint,
                        remote_fingerprint, written, status, last_error, attempts,
                        next_attempt_at, event_at,
                        extract(epoch FROM next_attempt_at)::float8 AS next_attempt_epoch, extract(epoch FROM event_at)::float8 AS event_epoch,
                        removal_reason, superseded_by, echoes, status_fingerprint, account_id, collection
                    FROM glooko_links
                ) l
                """ + " " + condition.sql,
            binds: condition.binds
        )
        var links: [GlookoLink] = []
        for try await text in try await connection.query(query, logger: logger).decode(String.self) {
            let row = try JSONDecoder().decode(Row.self, from: Data(text.utf8))
            let eventAt = Date(timeIntervalSince1970: row.event_epoch)
            var link = GlookoLink(
                sourceKind: row.source_kind, sourceId: row.source_id, guid: row.glooko_guid, origin: row.origin,
                desired: GlookoItem(fields: row.desired, eventAt: eventAt), eventAt: eventAt
            )
            link.desiredFingerprint = row.desired_fingerprint
            link.pushedFingerprint = row.pushed_fingerprint
            link.remoteFingerprint = row.remote_fingerprint
            link.written = row.written
            link.status = row.status
            link.lastError = row.last_error
            link.attempts = row.attempts
            link.nextAttemptAt = Date(timeIntervalSince1970: row.next_attempt_epoch)
            link.removalReason = row.removal_reason
            link.supersededBy = row.superseded_by
            link.echoes = row.echoes
            link.statusFingerprint = row.status_fingerprint
            links.append(link)
        }
        return links
    }

    func upsert(accountId: Int64, on connection: PostgresConnection, logger: Logger) async throws {
        let desiredText = String(decoding: try JSONEncoder().encode(JSONValue.object(desired.fields)), as: UTF8.self)
        let echoesText = String(decoding: try JSONEncoder().encode(echoes), as: UTF8.self)
        try await connection.query(
            """
            INSERT INTO glooko_links (account_id, source_kind, source_id, collection, glooko_guid, origin, desired, desired_fingerprint,
                pushed_fingerprint, remote_fingerprint, written, status, last_error, attempts, next_attempt_at, event_at,
                removal_reason, superseded_by, echoes, status_fingerprint)
            VALUES (\(accountId), \(sourceKind), \(sourceId), \(collection), \(guid), \(origin), \(desiredText)::jsonb, \(desiredFingerprint),
                \(pushedFingerprint), \(remoteFingerprint), \(written), \(status), \(lastError), \(Int32(attempts)), \(nextAttemptAt), \(eventAt),
                \(removalReason), \(supersededBy), \(echoesText)::jsonb, \(statusFingerprint))
            ON CONFLICT (account_id, source_kind, source_id) DO UPDATE SET
                desired = excluded.desired, desired_fingerprint = excluded.desired_fingerprint,
                pushed_fingerprint = excluded.pushed_fingerprint, remote_fingerprint = excluded.remote_fingerprint,
                written = excluded.written, status = excluded.status, last_error = excluded.last_error,
                attempts = excluded.attempts, next_attempt_at = excluded.next_attempt_at, event_at = excluded.event_at,
                removal_reason = excluded.removal_reason, superseded_by = excluded.superseded_by,
                echoes = excluded.echoes, status_fingerprint = excluded.status_fingerprint
            """,
            logger: logger
        )
    }
}
