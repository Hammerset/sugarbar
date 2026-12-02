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

/// Advances the cursor after each window so an interrupted backfill resumes where it stopped.
/// Only when every window was fetched does it remove the Glooko Doses Glooko no longer returns,
/// and never in a window that came back without any Doses, which is more likely an error than a fact.
/// Glooko's times are read in the store's Glooko zone, never the device's own. Doses stored while
/// another zone applied have other times and ids: the whole backfill span is then read once more
/// and those copies removed.
public func syncGlookoHistory(
    client: GlookoClient,
    store: HistoryStore,
    credentials: Credentials,
    now: Date = Date()
) async throws {
    var cursor = store.glookoCursor()
    let timeZone = store.glookoTimeZone()
    if cursor == nil { store.updateGlookoZones { $0.applied = timeZone.identifier } }
    let changedZone = store.glookoZones().applied != timeZone.identifier
    let rereads = store.lastGlookoReread().map { now.timeIntervalSince($0) >= glookoRereadInterval || $0 > now } ?? true
    let windows = changedZone
        ? glookoSyncWindows(cursor: nil, now: now)
        : glookoSyncWindows(cursor: cursor, now: now, lookback: rereads ? glookoRereadSpan : doseLookback)
    var fetched: [InsulinDose] = []
    var complete: [ClosedRange<Date>] = []
    for window in windows {
        let history = try await client.fetchHistory(
            email: credentials.email,
            password: credentials.password,
            from: window.lowerBound,
            to: window.upperBound,
            timeZone: timeZone
        )
        store.append(readings: history.readings)
        store.append(doses: history.doses)
        store.removeGlookoDoses(renumberedIn: history.doses)
        fetched += history.doses
        if history.hasEveryDose, !history.doses.isEmpty { complete.append(window) }
        let settled = window.upperBound < now.addingTimeInterval(-doseLookback) ? window.upperBound : nil
        if let advanced = [cursor, history.readings.last?.timestamp, settled].compactMap(\.self).max() {
            cursor = advanced
            store.setGlookoCursor(advanced)
        }
    }
    if let oldest = windows.first?.lowerBound.addingTimeInterval(glookoRemovalMargin) {
        for window in complete where window.upperBound > oldest {
            // Read in a zone further west, a recent Dose was stored with a time still to come.
            let end = changedZone && window == windows.last ? Date.distantFuture : window.upperBound
            store.removeGlookoDoses(in: max(window.lowerBound, oldest)...end, missingFrom: fetched)
        }
    }
    if rereads || changedZone { store.setLastGlookoReread(now) }
    if changedZone { store.updateGlookoZones { $0.applied = timeZone.identifier } }
}
