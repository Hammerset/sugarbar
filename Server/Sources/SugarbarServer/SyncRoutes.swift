import Foundation
import Hummingbird
import Logging
import PostgresNIO

struct SyncChange: Codable {
    let kind: String
    let id: String
    let updatedAt: String
    let deleted: Bool
    let payload: JSONValue?
    /// The `updatedAt` of the stored version this change was made from, or 1970 for none. Without it
    /// (apps from before it, and kinds that do not send it) the latest `updatedAt` wins.
    var base: String?
    var seq: Int64?
}

struct SyncRequest: Decodable {
    let deviceId: String?
    let cursor: Int64
    let changes: [SyncChange]

    enum CodingKeys: String, CodingKey { case deviceId, cursor, changes }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId)
        cursor = try container.decodeIfPresent(Int64.self, forKey: .cursor) ?? 0
        changes = try container.decodeIfPresent([SyncChange].self, forKey: .changes) ?? []
    }
}

struct SyncResponse: ResponseEncodable {
    let cursor: Int64
    let hasMore: Bool
    let changes: [SyncChange]
    var reset: Bool?
    /// So an app knows which newer kinds it can send here.
    var kinds: [String] = Sync.kinds.sorted()
    /// The stored version of each change not taken because it was made from another version.
    var refused: [SyncChange]?
}

enum Sync {
    static let pageSize = 500
    /// A later `updatedAt` would win against every normal edit until real time caught up.
    static let clockTolerance: TimeInterval = 5 * 60
    /// The kinds the apps write; `glookoStatus` and `glookoBridge` are the server's own.
    static let kinds: Set<String> = [
        "meal", "manualDose", "thresholds", "therapy", "dosing", "alerts", "therapyLearning", "therapyProposal", "historyUpload", "glookoSettings",
        "penDose", "pen",
        "food", "contextNote",
    ]

    static func handle(request: Request, context: AppContext, db: PostgresClient) async throws -> SyncResponse {
        let accountId = try context.accountId
        let body = try await request.decode(as: SyncRequest.self, context: context)
        guard body.cursor >= 0 else { throw APIError.badRequest("cursor must not be negative") }

        let latest = Date().addingTimeInterval(clockTolerance)
        var batch = RecordBatch()
        var based: [String: (change: SyncChange, updatedAt: Date, base: Date)] = [:]
        for (index, change) in body.changes.enumerated() {
            guard !change.kind.isEmpty, !change.id.isEmpty else {
                throw APIError.badRequest("changes.\(index): kind and id must not be empty")
            }
            guard let updatedAt = Timestamps.parse(change.updatedAt) else {
                throw APIError.badRequest("changes.\(index).updatedAt is not an ISO 8601 timestamp")
            }
            guard kinds.contains(change.kind) else { throw APIError.badRequest("changes.\(index).kind \(change.kind.prefix(40)) is not a kind this server stores") }
            guard updatedAt <= latest else {
                throw APIError.badRequest("changes.\(index).updatedAt is more than \(Int(clockTolerance / 60)) minutes ahead of the server's clock; check this device's date and time")
            }
            if let text = change.base {
                guard let base = Timestamps.parse(text) else { throw APIError.badRequest("changes.\(index).base is not an ISO 8601 timestamp") }
                based["\(change.kind)/\(change.id)"] = (change, updatedAt, base)
            }
            try batch.append(kind: change.kind, id: change.id, updatedAt: updatedAt, deleted: change.deleted, payload: change.payload ?? .object([:]))
        }

        return try await db.withTransaction(logger: context.logger) { connection in
            // Seqs only grow, so a cursor past the newest one comes from another database (a rebuild or
            // re-seed) and would hide every row at or below it. Checked before this request's own rows
            // raise the newest seq; the cursor is echoed so an app that predates `reset` stays where it is.
            var cursorIsAhead = false
            if body.cursor > 0 {
                let newest = try await connection.query(
                    "SELECT coalesce(max(seq), 0) FROM records WHERE account_id = \(accountId)",
                    logger: context.logger
                )
                for try await seq in newest.decode(Int64.self) { cursorIsAhead = body.cursor > seq }
            }
            let refused = try await refusedChanges(based, accountId: accountId, on: connection, logger: context.logger)
            try await Records.store(
                batch.without(Set(refused.map { "\($0.kind)/\($0.id)" })),
                accountId: accountId,
                on: connection,
                logger: context.logger
            )
            if cursorIsAhead {
                return SyncResponse(cursor: body.cursor, hasMore: false, changes: [], reset: true, refused: refused.isEmpty ? nil : refused)
            }
            let rows = try await connection.query(
                """
                SELECT seq, kind, id, updated_at, deleted, payload::text
                FROM records
                WHERE account_id = \(accountId) AND seq > \(body.cursor)
                ORDER BY seq
                LIMIT \(pageSize + 1)
                """,
                logger: context.logger
            )
            var changes = try await decode(rows)
            let hasMore = changes.count > pageSize
            if hasMore { changes.removeLast() }
            return SyncResponse(cursor: changes.last?.seq ?? body.cursor, hasMore: hasMore, changes: changes, refused: refused.isEmpty ? nil : refused)
        }
    }

    /// The stored version of every change made from another one. A change sent again after its answer was
    /// lost is already stored and is not refused. Holds the account's write lock from here to the commit.
    private static func refusedChanges(
        _ based: [String: (change: SyncChange, updatedAt: Date, base: Date)], accountId: Int64, on connection: PostgresConnection, logger: Logger
    ) async throws -> [SyncChange] {
        guard !based.isEmpty else { return [] }
        try await Records.lock(accountId: accountId, on: connection, logger: logger)
        let rows = try await connection.query(
            """
            SELECT seq, kind, id, updated_at, deleted, payload::text
            FROM records
            WHERE account_id = \(accountId) AND kind || '/' || id = ANY(\(Array(based.keys)))
            ORDER BY seq
            """,
            logger: logger
        )
        return try await decode(rows).filter { stored in
            guard let change = based["\(stored.kind)/\(stored.id)"] else { return false }
            if stored.updatedAt == Timestamps.format(change.updatedAt), stored.payload == change.change.payload { return false }
            return stored.updatedAt != Timestamps.format(change.base) || change.updatedAt <= change.base
        }
    }

    private static func decode(_ rows: PostgresRowSequence) async throws -> [SyncChange] {
        let decoder = JSONDecoder()
        var changes: [SyncChange] = []
        for try await (seq, kind, id, updatedAt, isDeleted, payload) in rows.decode((Int64, String, String, Date, Bool, String).self) {
            changes.append(SyncChange(
                kind: kind,
                id: id,
                updatedAt: Timestamps.format(updatedAt),
                deleted: isDeleted,
                payload: try decoder.decode(JSONValue.self, from: Data(payload.utf8)),
                seq: seq
            ))
        }
        return changes
    }
}
