import Foundation

public let glookoBackfillSpan: TimeInterval = 90 * 86400
public let glookoChunkSpan: TimeInterval = 7 * 86400
/// Once a day the sync re-reads this far back, so edits made in Glooko later (a pen dose marked as
/// priming, a deleted entry) reach History.
public let glookoRereadSpan: TimeInterval = 14 * 86400
public let glookoRereadInterval: TimeInterval = 86400
/// Removal stays clear of the oldest edge, in case Glooko treats its start bound as exclusive.
public let glookoRemovalMargin: TimeInterval = 60

/// Always re-reads `lookback`, because a Pen can sync Doses hours after they were given.
public func glookoSyncWindows(cursor: Date?, now: Date, lookback: TimeInterval = doseLookback) -> [ClosedRange<Date>] {
    let earliest = now.addingTimeInterval(-glookoBackfillSpan)
    let resume = cursor.map { $0.addingTimeInterval(-3600) } ?? earliest
    var start = max(earliest, min(resume, now.addingTimeInterval(-lookback)))
    let end = now.addingTimeInterval(60)
    var windows: [ClosedRange<Date>] = []
    while start < end {
        let chunkEnd = end.timeIntervalSince(start) < glookoChunkSpan + 3600 ? end : start.addingTimeInterval(glookoChunkSpan)
        windows.append(start...chunkEnd)
        start = chunkEnd
    }
    return windows
}
