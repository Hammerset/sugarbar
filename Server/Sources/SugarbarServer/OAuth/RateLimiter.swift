import Foundation
import Synchronization

/// Counts events per key in a sliding window, in memory. One instance serves one server process,
/// which is all there is for a single owner.
final class RateLimiter: Sendable {
    private let events = Mutex<[String: [ContinuousClock.Instant]]>([:])

    /// Records an event and says whether it is within `limit` for the window.
    func allow(_ key: String, limit: Int, per window: Duration) -> Bool {
        let now = ContinuousClock.now
        return events.withLock { events in
            var recent = events[key, default: []].filter { now - $0 < window }
            guard recent.count < limit else {
                events[key] = recent
                return false
            }
            recent.append(now)
            events[key] = recent
            return true
        }
    }

    /// Whether `limit` events already happened in the window, without recording one.
    func exhausted(_ key: String, limit: Int, per window: Duration) -> Bool {
        let now = ContinuousClock.now
        return events.withLock { events in
            events[key, default: []].filter { now - $0 < window }.count >= limit
        }
    }

    func record(_ key: String) {
        let now = ContinuousClock.now
        events.withLock { $0[key, default: []].append(now) }
    }
}
