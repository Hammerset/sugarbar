import Foundation
import Logging
import PostgresNIO

/// Fixed-window counters in Postgres, so limits hold across instances and survive scale-to-zero.
struct RateLimits: Sendable {
    let db: PostgresClient

    /// Counts one event and says whether it is within `limit` for the current window.
    func allow(_ key: String, limit: Int, per window: Duration, logger: Logger) async throws -> Bool {
        try await hit(key, window: window, logger: logger) <= limit
    }

    func record(_ key: String, per window: Duration, logger: Logger) async throws {
        _ = try await hit(key, window: window, logger: logger)
    }

    func count(_ key: String, per window: Duration, logger: Logger) async throws -> Int {
        let start = Self.windowStart(window)
        for try await count in try await db.query(
            "SELECT count FROM rate_limits WHERE key = \(key) AND window_start = \(start)", logger: logger
        ).decode(Int.self) {
            return count
        }
        return 0
    }

    private func hit(_ key: String, window: Duration, logger: Logger) async throws -> Int {
        let start = Self.windowStart(window)
        var count = 0
        for try await value in try await db.query(
            """
            INSERT INTO rate_limits (key, window_start, count) VALUES (\(key), \(start), 1)
            ON CONFLICT (key, window_start) DO UPDATE SET count = rate_limits.count + 1
            RETURNING count
            """,
            logger: logger
        ).decode(Int.self) {
            count = value
        }
        if count == 1 {
            try await db.query("DELETE FROM rate_limits WHERE window_start < now() - interval '1 day'", logger: logger)
        }
        return count
    }

    static func windowStart(_ window: Duration) -> Date {
        let seconds = Double(window.components.seconds)
        return Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / seconds).rounded(.down) * seconds)
    }
}
