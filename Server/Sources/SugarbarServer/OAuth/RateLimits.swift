import Foundation
import Logging
import PostgresNIO
import Synchronization

/// Fixed-window counters in Postgres, so limits hold across instances and survive scale-to-zero.
/// Each instance also counts in memory and refuses on its own once a key is over its limit, so a
/// flood costs the database at most `limit` writes per window and instance.
struct RateLimits: Sendable {
    let db: PostgresClient
    private let local = LocalWindows()

    init(db: PostgresClient) { self.db = db }

    /// Counts one event and says whether it is within `limit` for the current window.
    func allow(_ key: String, limit: Int, per window: Duration, logger: Logger) async throws -> Bool {
        let start = Self.windowStart(window)
        guard local.hit(key, windowStart: start) <= limit else { return false }
        return try await hit(key, windowStart: start, logger: logger) <= limit
    }

    struct LoginBackoff: Sendable {
        let freeFailures: Int
        let base: TimeInterval
        let maximum: TimeInterval
        static let forgetAfter: TimeInterval = 86400
    }

    /// Records a failed sign-in for `key` up front, in one statement, so concurrent attempts cannot
    /// all slip past the count. False while the key still has to wait: after the free failures the
    /// wait doubles with each one. A refused attempt is not counted, so it does not extend the wait.
    func reserveLoginAttempt(_ key: String, backoff: LoginBackoff, logger: Logger) async throws -> Bool {
        let forget = LoginBackoff.forgetAfter
        var failures: Int?
        for try await value in try await db.query(
            """
            INSERT INTO login_failures (key, failures, last_at) VALUES (\(key), 1, now())
            ON CONFLICT (key) DO UPDATE SET
                failures = CASE WHEN login_failures.last_at < now() - make_interval(secs => \(forget)) THEN 1 ELSE login_failures.failures + 1 END,
                last_at = now()
            WHERE login_failures.last_at < now() - make_interval(secs => \(forget))
                OR login_failures.failures < \(backoff.freeFailures)
                OR login_failures.last_at + make_interval(secs => least(
                    \(backoff.maximum),
                    \(backoff.base) * power(2::float8, least(login_failures.failures - \(backoff.freeFailures), 30)::float8)
                )) <= now()
            RETURNING failures
            """,
            logger: logger
        ).decode(Int.self) {
            failures = value
        }
        if failures == 1 {
            try await db.query("DELETE FROM login_failures WHERE last_at < now() - make_interval(secs => \(forget))", logger: logger)
        }
        return failures != nil
    }

    func clearLoginFailures(_ key: String, logger: Logger) async throws {
        try await db.query("DELETE FROM login_failures WHERE key = \(key)", logger: logger)
    }

    private func hit(_ key: String, windowStart start: Date, logger: Logger) async throws -> Int {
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

    /// Whole seconds until the current window ends, for `Retry-After`.
    static func secondsLeft(in window: Duration) -> Int {
        let seconds = Double(window.components.seconds)
        return max(1, Int((windowStart(window).timeIntervalSince1970 + seconds - Date().timeIntervalSince1970).rounded(.up)))
    }
}

private final class LocalWindows: Sendable {
    private static let capacity = 10_000
    private let counts = Mutex<[String: (start: Date, count: Int)]>([:])

    func hit(_ key: String, windowStart start: Date) -> Int {
        counts.withLock { counts in
            if counts.count >= Self.capacity, counts[key] == nil { counts.removeAll() }
            let count = (counts[key].flatMap { $0.start == start ? $0.count : nil } ?? 0) + 1
            counts[key] = (start, count)
            return count
        }
    }
}
