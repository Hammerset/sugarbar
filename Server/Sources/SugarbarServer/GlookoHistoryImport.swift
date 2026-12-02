import Foundation
import Logging
import PostgresNIO
import SugarbarCore

/// Reads pen Doses, Doses typed into the Glooko app and CGM Readings from Glooko's graph into
/// `doses` and `readings`, where the apps and the MCP find them. Each window is re-read whole and
/// stored before the cursor moves, so a failed run is caught up by the next. Only when every window
/// came back complete does Glooko's absence of a stored Dose count: it becomes a tombstone.
/// Glooko's times are read in the account's Glooko zone; when that zone changes, the whole backfill
/// span is read again and the Doses stored under the old zone's times are removed.
struct GlookoHistoryImport {
    static let announcementKind = "historyUpload"
    /// The apps re-download this much recent History on every sync; older changes must be announced.
    static let announceOlderThan: TimeInterval = 3 * 3600

    let accountId: Int64
    let db: PostgresClient
    let logger: Logger
    let client: GlookoClient
    let wallClock: GlookoWallClock
    let now: Date

    private struct Progress {
        var cursor: Date?
        var rereadAt: Date?
        var zone: String?
    }

    func run() async throws {
        var progress = try await load()
        let zone = wallClock.timeZone.identifier
        if progress.cursor == nil { progress.zone = zone }
        let changedZone = progress.zone != zone
        let rereads = progress.rereadAt.map { now.timeIntervalSince($0) >= glookoRereadInterval || $0 > now } ?? true
        let windows = changedZone
            ? glookoSyncWindows(cursor: nil, now: now)
            : glookoSyncWindows(cursor: progress.cursor, now: now, lookback: rereads ? glookoRereadSpan : doseLookback)
        var fetched = Set<String>()
        var complete: [ClosedRange<Date>] = []
        for window in windows {
            let history = try await client.graphHistory(
                from: wallClock.format(window.lowerBound), to: wallClock.format(window.upperBound), timeZone: wallClock.timeZone
            )
            fetched.formUnion(history.doses.map(\.id))
            if history.hasEveryDose, !history.doses.isEmpty { complete.append(window) }
            let settled = window.upperBound < now.addingTimeInterval(-doseLookback) ? window.upperBound : nil
            let advanced = [progress.cursor, history.readings.last?.timestamp, settled].compactMap(\.self).max()
            progress.cursor = advanced
            let saved = progress
            try await db.withTransaction(logger: logger) { connection in
                var changed = try await store(history, on: connection)
                changed += try await removeRenumbered(history.doses, on: connection)
                try await announce(changed, on: connection)
                try await save(saved, on: connection)
            }
        }
        if let oldest = windows.first?.lowerBound.addingTimeInterval(glookoRemovalMargin), !complete.isEmpty {
            try await db.withTransaction(logger: logger) { connection in
                var removed: [Int64] = []
                for window in complete where window.upperBound > oldest {
                    // Read in a zone further west, a recent Dose was stored with a time still to come.
                    let end = changedZone && window == windows.last ? Date.distantFuture : window.upperBound
                    removed += try await removeMissing(in: max(window.lowerBound, oldest)...end, fetched: fetched, on: connection)
                }
                try await announce(removed, on: connection)
            }
        }
        if rereads || changedZone { progress.rereadAt = now }
        if changedZone { progress.zone = zone }
        let saved = progress
        try await db.withConnection { connection in try await save(saved, on: connection) }
    }

    // MARK: Storing

    /// Returns the times of the Readings and Doses that are new or changed.
    private func store(_ history: GlookoHistory, on connection: PostgresConnection) async throws -> [Int64] {
        let readings = history.readings.compactMap { reading -> Reading? in
            guard Readings.plausibleValues.contains(reading.value) else { return nil }
            return Reading(t: Int64(reading.timestamp.timeIntervalSince1970.rounded()), v: reading.value, trend: 0)
        }
        var changed = try await Readings.store(readings, accountId: accountId, on: connection, logger: logger).map(\.t)
        guard !history.doses.isEmpty else { return changed }
        let encoder = JSONEncoder()
        let ids = history.doses.map(\.id)
        let times = history.doses.map { Int64($0.timestamp.timeIntervalSince1970.rounded(.down)) }
        let payloads = try history.doses.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        for try await t in try await connection.query(
            """
            INSERT INTO doses (account_id, id, t, payload, deleted)
            SELECT \(accountId), id, t, payload::jsonb, false
            FROM unnest(\(ids)::text[], \(times)::bigint[], \(payloads)::text[]) AS d(id, t, payload)
            ON CONFLICT (account_id, id) DO UPDATE SET t = excluded.t, payload = excluded.payload, deleted = false
            WHERE doses.deleted OR doses.t <> excluded.t OR doses.payload <> excluded.payload
            RETURNING t
            """,
            logger: logger
        ).decode(Int64.self) {
            changed.append(t)
        }
        return changed
    }

    /// Glooko Doses sharing a kind and time are numbered afresh on every read. When one of them is
    /// removed in Glooko the rest move down, and the highest stored number is a second copy of a Dose.
    private func removeRenumbered(_ doses: [InsulinDose], on connection: PostgresConnection) async throws -> [Int64] {
        guard !doses.isEmpty else { return [] }
        let ids = doses.map(\.id)
        let keys = Array(Set(ids.map(Self.sameTimeKey)))
        return try await tombstones(on: connection, """
            UPDATE doses SET deleted = true, payload = '{}'::jsonb
            WHERE account_id = \(accountId) AND NOT deleted
                AND split_part(id, '#', 1) = ANY(\(keys)::text[]) AND NOT (id = ANY(\(ids)::text[]))
            RETURNING t
            """)
    }

    private func removeMissing(in interval: ClosedRange<Date>, fetched: Set<String>, on connection: PostgresConnection) async throws -> [Int64] {
        // Stored `t` is whole seconds rounded down: these bounds keep every match inside the interval.
        let from = Int64(interval.lowerBound.timeIntervalSince1970.rounded(.up))
        let to = interval.upperBound == .distantFuture ? Int64.max : Int64(interval.upperBound.timeIntervalSince1970.rounded(.down)) - 1
        return try await tombstones(on: connection, """
            UPDATE doses SET deleted = true, payload = '{}'::jsonb
            WHERE account_id = \(accountId) AND NOT deleted AND t BETWEEN \(from) AND \(to)
                AND id NOT LIKE 'manual-%' AND NOT (id = ANY(\(Array(fetched))::text[]))
            RETURNING t
            """)
    }

    private func tombstones(on connection: PostgresConnection, _ query: PostgresQuery) async throws -> [Int64] {
        var times: [Int64] = []
        for try await t in try await connection.query(query, logger: logger).decode(Int64.self) {
            times.append(t)
        }
        return times
    }

    static func sameTimeKey(_ id: String) -> String {
        String(id.split(separator: "#", maxSplits: 1).first ?? Substring(id))
    }

    // MARK: Telling the apps

    /// Like an app that uploaded older History: a `historyUpload` record per month, its range growing,
    /// makes every device fetch that range again.
    private func announce(_ times: [Int64], on connection: PostgresConnection) async throws {
        let before = Int64(now.addingTimeInterval(-Self.announceOlderThan).timeIntervalSince1970)
        let old = times.filter { $0 < before }
        guard !old.isEmpty else { return }
        var batch = RecordBatch()
        for (month, group) in Dictionary(grouping: old, by: Self.month) {
            let id = "glooko/\(month)"
            var from = group.min()!, to = group.max()!
            for try await payload in try await connection.query(
                "SELECT payload::text FROM records WHERE account_id = \(accountId) AND kind = \(Self.announcementKind) AND id = \(id) AND NOT deleted",
                logger: logger
            ).decode(String.self) {
                if let range = try? JSONDecoder().decode(Range.self, from: Data(payload.utf8)) {
                    from = min(from, range.from)
                    to = max(to, range.to)
                }
            }
            try batch.append(kind: Self.announcementKind, id: id, updatedAt: now, deleted: false, payload: try JSONValue(encoding: Range(from: from, to: to)))
        }
        try await Records.store(batch, accountId: accountId, on: connection, logger: logger, serverWrite: true)
    }

    private struct Range: Codable {
        let from: Int64
        let to: Int64
    }

    private static func month(_ t: Int64) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month], from: Date(timeIntervalSince1970: TimeInterval(t)))
        return String(format: "%04d-%02d", parts.year!, parts.month!)
    }

    // MARK: Progress

    private func load() async throws -> Progress {
        let rows = try await db.query(
            "SELECT history_cursor, history_reread_at, history_zone FROM glooko_state WHERE account_id = \(accountId)",
            logger: logger
        )
        for try await (cursor, rereadAt, zone) in rows.decode((Date?, Date?, String?).self) {
            return Progress(cursor: cursor, rereadAt: rereadAt, zone: zone)
        }
        return Progress()
    }

    private func save(_ progress: Progress, on connection: PostgresConnection) async throws {
        try await connection.query(
            """
            UPDATE glooko_state SET history_cursor = \(progress.cursor), history_reread_at = \(progress.rereadAt), history_zone = \(progress.zone)
            WHERE account_id = \(accountId)
            """,
            logger: logger
        )
    }
}
