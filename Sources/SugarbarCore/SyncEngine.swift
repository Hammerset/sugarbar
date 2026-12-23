#if canImport(CryptoKit)
import Foundation

public struct SyncStatus: Equatable, Sendable {
    public var lastSync: Date?
    public var pendingCount: Int
    public var lastError: String?
    /// The Sync Server is too old to take pen scans: they stay on this device until it is updated.
    public var serverLacksPens: Bool

    public init(lastSync: Date? = nil, pendingCount: Int = 0, lastError: String? = nil, serverLacksPens: Bool = false) {
        self.lastSync = lastSync
        self.pendingCount = pendingCount
        self.lastError = lastError
        self.serverLacksPens = serverLacksPens
    }
}

/// What a sync changed on this device, so the app can refresh what depends on it.
public struct SyncAppliedChanges: Equatable, Sendable {
    public var meals: Set<UUID> = []
    public var history = false
    public var settings = false
    public var glooko = false

    public init(meals: Set<UUID> = [], history: Bool = false, settings: Bool = false, glooko: Bool = false) {
        self.meals = meals
        self.history = history
        self.settings = settings
        self.glooko = glooko
    }

    public var isEmpty: Bool { meals.isEmpty && !history && !settings && !glooko }
}

/// Local-first sync with a Sync Server. Local edits are found by comparing each record with what this
/// device last synced (so every write path is covered), queued in a durable outbox, and pushed with
/// `POST /v1/sync`, which also pulls everything after the cursor. Latest `updatedAt` wins per record.
/// With no configuration it does nothing at all.
@MainActor
public final class SyncEngine {
    public var mealsWillChange: ([UUID]) -> Void = { _ in }
    public var onRemoteChanges: (SyncAppliedChanges) -> Void = { _ in }

    private let configuration: () -> SyncConfiguration?
    private let stateStore: SyncStateStore
    private let local: SyncLocalRecords
    private let history: HistoryStore
    private let transport: HTTPTransport
    private let now: () -> Date
    private let recordBatchSize: Int
    private let readingBatchSize: Int
    private var state: SyncState?
    private var serverLacksPens = false

    static let historyDays: TimeInterval = 90 * 86400
    static let downloadOverlap: TimeInterval = 3 * 3600
    static let deepDownloadOverlap: TimeInterval = 3 * 86400
    static let doseDownloadOverlap: TimeInterval = 3 * 86400
    static let deepDownloadInterval: TimeInterval = 86400

    public init(
        configuration: @escaping () -> SyncConfiguration?,
        stateStore: SyncStateStore,
        meals: MealStore,
        history: HistoryStore,
        settings: SettingsStore,
        transport: HTTPTransport,
        now: @escaping () -> Date = Date.init,
        recordBatchSize: Int = 200,
        readingBatchSize: Int = SyncClient.pageLimit
    ) {
        self.configuration = configuration
        self.stateStore = stateStore
        self.local = SyncLocalRecords(meals: meals, history: history, settings: settings)
        self.history = history
        self.transport = transport
        self.now = now
        self.recordBatchSize = recordBatchSize
        self.readingBatchSize = readingBatchSize
    }

    public var status: SyncStatus {
        let state = state ?? stateStore.load()
        return SyncStatus(lastSync: state?.lastSync, pendingCount: state?.pendingCount ?? 0, lastError: state?.lastError, serverLacksPens: serverLacksPens)
    }

    public var glooko: GlookoBridgeInfo {
        (state ?? stateStore.load())?.glooko ?? GlookoBridgeInfo()
    }

    public var serverAlerts: ServerAlertStatus? {
        (state ?? stateStore.load())?.serverAlerts
    }

    /// Asks the Sync Server to send to Glooko or stop, through a synced `glookoSettings` record.
    /// The time zone lets the server write Glooko's local wall-clock times. It stays the one this
    /// device already reads Glooko in, so switching while travelling does not move every Dose.
    public func setGlookoSending(_ enabled: Bool, timeZone: TimeZone? = nil) {
        guard let configuration = configuration() else { return }
        prepareState(for: configuration)
        guard var state else { return }
        var info = state.glooko ?? GlookoBridgeInfo()
        let settings = GlookoBridgeSettings(enabled: enabled, timeZone: (timeZone ?? history.glookoTimeZone()).identifier)
        let stamp = max(SyncStamp(date: now()), (info.settingsUpdatedAt ?? 0) + 1)
        info.settings = settings
        info.settingsUpdatedAt = stamp
        state.glooko = info
        state.enqueue(SyncChange(kind: GlookoBridgeInfo.settingsKind, id: SyncKind.settingsRecordId, updatedAt: stamp, deleted: false, payload: try? JSONValue(encoding: settings)))
        self.state = state
        shareGlookoZone()
        save()
    }

    /// Queues local edits without touching the network, so each one is stamped close to when it happened.
    public func recordLocalChanges() {
        guard let configuration = configuration() else { return }
        prepareState(for: configuration)
        scanAndSave()
    }

    public func sync() async throws {
        guard let configuration = configuration() else { return }
        prepareState(for: configuration)
        let client = SyncClient(configuration: configuration, transport: transport)
        serverLacksPens = false
        do {
            scanAndSave()
            try await exchangeRecords(client)
            if state?.hasPulledEverything == false {
                claimUnsyncedSettings()
                state?.hasPulledEverything = true
                save()
                try await exchangeRecords(client)
            }
            try await uploadReadings(client)
            // Downloading first lets a deletion from another device land before this one re-sends the month.
            try await downloadHistory(client)
            try await uploadGlookoDoses(client)
            if hasChangesToSend { try await exchangeRecords(client) }
            state?.lastSync = now()
            state?.lastError = nil
            save()
        } catch {
            state?.lastError = error.sugarbarMessage
            save()
            throw error
        }
    }

    private func prepareState(for configuration: SyncConfiguration) {
        let url = configuration.serverURL.absoluteString
        if state == nil { state = stateStore.load() }
        if state?.serverURL != url {
            state = SyncState(serverURL: url)
            save()
        }
        shareGlookoZone()
    }

    /// The Glooko read runs apart from sync and has only the History store to learn the bridge's zone from.
    private func shareGlookoZone() {
        let zone = state?.glooko?.settings?.timeZone
        if history.glookoZones().bridge != zone { history.updateGlookoZones { $0.bridge = zone } }
    }

    private func save() {
        if let state { stateStore.save(state) }
    }

    // MARK: Records

    private func scanAndSave() {
        let passedOn = scan()
        save()
        local.forgetDeletedMeals(passedOn)
    }

    /// A record is deleted elsewhere only when the user deleted it here. One that is merely missing
    /// (a wiped, torn or unreadable store) is fetched again from the server, as is a settings section
    /// that reads as defaults because nothing is stored for it. Returns the Meal deletions now queued.
    private func scan() -> Set<String> {
        guard var state else { return [] }
        let stamp = SyncStamp(date: now())
        var stale: [SyncKind: [RemoteRecord]] = [:]
        var passedOn: Set<String> = []
        var lostSomething = false
        let settingsWiped = state.settingsMarker != nil && local.settings.syncMarker() != state.settingsMarker
        for kind in SyncKind.allCases {
            let records = local.records(of: kind)
            var entries = state.index[kind] ?? [:]
            let isFirstScan = !state.scannedKinds.contains(kind)
            for (id, record) in records {
                if let entry = entries[id] {
                    if entry.deleted, !kind.isSettings {
                        stale[kind, default: []].append(RemoteRecord(id: id, payload: nil))
                        continue
                    }
                    guard entry.fingerprint != record.fingerprint else {
                        entries[id]?.lost = nil
                        continue
                    }
                    if kind.isSettings, entry.updatedAt != nil, record.fingerprint == local.defaultFingerprint(of: kind),
                       entry.isLost || settingsWiped || !local.hasStoredSettings(of: kind) {
                        lostSomething = lostSomething || !entry.isLost
                        entries[id]?.lost = true
                        continue
                    }
                    let updatedAt = max(stamp, (entry.updatedAt ?? 0) + 1)
                    entries[id] = SyncIndexEntry(updatedAt: updatedAt, deleted: false, fingerprint: record.fingerprint)
                    state.enqueue(SyncChange(kind: kind.rawValue, id: id, updatedAt: updatedAt, deleted: false, payload: record.payload))
                } else if kind.isSettings {
                    entries[id] = SyncIndexEntry(updatedAt: nil, deleted: false, fingerprint: record.fingerprint)
                } else {
                    // Data from before sync keeps its own time, so a deletion made elsewhere since still wins.
                    let own = record.timestamp.map { SyncStamp(date: $0) } ?? stamp
                    let updatedAt = isFirstScan ? min(stamp, own) : stamp
                    entries[id] = SyncIndexEntry(updatedAt: updatedAt, deleted: false, fingerprint: record.fingerprint)
                    state.enqueue(SyncChange(kind: kind.rawValue, id: id, updatedAt: updatedAt, deleted: false, payload: record.payload))
                }
            }
            if !kind.isSettings {
                let deletedHere = local.deletedIds(of: kind)
                for (id, entry) in entries where !entry.deleted && records[id] == nil {
                    guard deletedHere.contains(id) else {
                        lostSomething = lostSomething || !entry.isLost
                        entries[id]?.lost = true
                        continue
                    }
                    let updatedAt = max(stamp, (entry.updatedAt ?? 0) + 1)
                    entries[id] = SyncIndexEntry(updatedAt: updatedAt, deleted: true, fingerprint: nil)
                    state.enqueue(SyncChange(kind: kind.rawValue, id: id, updatedAt: updatedAt, deleted: true, payload: nil))
                }
                if kind == .meal { passedOn = deletedHere }
            }
            state.index[kind] = entries
            state.scannedKinds.insert(kind)
        }
        if lostSomething { state.cursor = 0 }
        if state.settingsMarker == nil || settingsWiped {
            let marker = UUID().uuidString
            local.settings.setSyncMarker(marker)
            if local.settings.syncMarker() == marker { state.settingsMarker = marker }
        }
        self.state = state
        var changes = SyncAppliedChanges()
        for (kind, records) in stale {
            changes.merge(applyLocally(records, of: kind).changes)
        }
        if !changes.isEmpty { onRemoteChanges(changes) }
        return passedOn
    }

    /// Settings this device had before its first sync are uploaded only when the server had none and
    /// the user had changed them from the defaults; otherwise a fresh install would overwrite real settings.
    private func claimUnsyncedSettings() {
        guard var state else { return }
        let stamp = SyncStamp(date: now())
        for kind in SyncKind.allCases where kind.isSettings {
            let id = SyncKind.settingsRecordId
            guard let entry = state.index[kind]?[id], entry.updatedAt == nil,
                  let record = local.records(of: kind)[id],
                  record.fingerprint != local.defaultFingerprint(of: kind)
            else { continue }
            state.index[kind]?[id] = SyncIndexEntry(updatedAt: stamp, deleted: false, fingerprint: record.fingerprint)
            state.enqueue(SyncChange(kind: kind.rawValue, id: id, updatedAt: stamp, deleted: false, payload: record.payload))
        }
        self.state = state
    }

    private func exchangeRecords(_ client: SyncClient) async throws {
        var rounds = 0
        while let state, rounds < 10_000 {
            rounds += 1
            let batch = try requestBatch(from: state)
            let response: SyncResponse
            do {
                response = try await client.sync(SyncRequest(deviceId: state.deviceId.uuidString, cursor: state.cursor, changes: batch))
            } catch let SyncError.server(status, message) where status == 400 && !serverLacksPens
                && message?.contains("not a kind") == true && batch.contains(where: { SyncKind.newerThanSomeServers.contains($0.kind) }) {
                // Everything else must not wait for the server to be updated.
                serverLacksPens = true
                continue
            }
            self.state?.outbox.removeAll { queued in
                batch.contains { $0.kind == queued.kind && $0.id == queued.id && $0.updatedAt == queued.updatedAt }
            }
            applyRemote(response.changes)
            let current = self.state?.cursor ?? 0
            // A scan that found lost records while the request was out has already moved the cursor back.
            let startsOver = (response.reset == true && state.cursor > 0) || current < state.cursor
            self.state?.cursor = startsOver ? 0 : max(response.cursor, current)
            save()
            guard startsOver || response.hasMore || hasChangesToSend else { return }
        }
    }

    private var hasChangesToSend: Bool { !sendable(state?.outbox ?? []).isEmpty }

    private func sendable(_ outbox: [SyncChange]) -> [SyncChange] {
        serverLacksPens ? outbox.filter { !SyncKind.newerThanSomeServers.contains($0.kind) } : outbox
    }

    private func requestBatch(from state: SyncState) throws -> [SyncChange] {
        var batch = Array(sendable(state.outbox).prefix(recordBatchSize))
        let encoder = JSONEncoder()
        while batch.count > 1,
              try encoder.encode(SyncRequest(deviceId: state.deviceId.uuidString, cursor: state.cursor, changes: batch)).count > SyncClient.maximumBodyBytes * 9 / 10 {
            batch = Array(batch.prefix(batch.count / 2))
        }
        return batch
    }

    private func applyRemote(_ changes: [SyncChange]) {
        guard let state else { return }
        var newest: [SyncKind: [String: SyncChange]] = [:]
        var applied = SyncAppliedChanges()
        for change in changes {
            if GlookoBridgeInfo.kinds.contains(change.kind) {
                applied.merge(applyGlooko(change))
                continue
            }
            if change.kind == ServerAlertStatus.kind {
                self.state?.serverAlerts = change.deleted ? nil : try? change.payload?.decode(ServerAlertStatus.self)
                continue
            }
            if change.kind == HistoryRange.kind {
                if !change.id.hasPrefix(state.deviceId.uuidString), let range = try? change.payload?.decode(HistoryRange.self) {
                    self.state?.pendingDownloads.append(range)
                }
                continue
            }
            guard let kind = SyncKind(rawValue: change.kind) else { continue }
            if let entry = state.index[kind]?[change.id], !entry.isLost, let known = entry.updatedAt, change.updatedAt <= known { continue }
            if let seen = newest[kind]?[change.id], seen.updatedAt >= change.updatedAt { continue }
            newest[kind, default: [:]][change.id] = change
        }
        for (kind, byId) in newest {
            let records = byId.values.map { RemoteRecord(id: $0.id, payload: $0.deleted ? nil : $0.payload) }
            let result = applyLocally(records, of: kind)
            applied.merge(result.changes)
            for (id, fingerprint) in result.fingerprints {
                guard let change = byId[id] else { continue }
                // A record that did not stay stored is marked lost here, so the next scan does not start over for it.
                let lost: Bool? = !change.deleted && fingerprint == nil ? true : nil
                self.state?.index[kind, default: [:]][id] = SyncIndexEntry(updatedAt: change.updatedAt, deleted: change.deleted, fingerprint: fingerprint, lost: lost)
                self.state?.outbox.removeAll { $0.kind == kind.rawValue && $0.id == id }
            }
        }
        if !applied.isEmpty { onRemoteChanges(applied) }
    }

    private func applyGlooko(_ change: SyncChange) -> SyncAppliedChanges {
        var info = state?.glooko ?? GlookoBridgeInfo()
        let before = info
        switch change.kind {
        case GlookoBridgeInfo.settingsKind:
            guard change.updatedAt > (info.settingsUpdatedAt ?? .min) else { return SyncAppliedChanges() }
            info.settingsUpdatedAt = change.updatedAt
            info.settings = change.deleted ? nil : try? change.payload?.decode(GlookoBridgeSettings.self)
        case GlookoBridgeInfo.summaryKind:
            info.summary = change.deleted ? nil : try? change.payload?.decode(GlookoBridgeSummary.self)
        default:
            info.items[change.id] = change.deleted ? nil : try? change.payload?.decode(GlookoItemStatus.self)
        }
        guard info != before else { return SyncAppliedChanges() }
        state?.glooko = info
        shareGlookoZone()
        var applied = SyncAppliedChanges(glooko: true)
        if info.echoes != before.echoes, info.echoes != history.glookoEchoes() {
            history.setGlookoEchoes(info.echoes)
            applied.history = true
        }
        return applied
    }

    private func applyLocally(_ records: [RemoteRecord], of kind: SyncKind) -> (fingerprints: [String: String?], changes: SyncAppliedChanges) {
        if kind == .meal {
            mealsWillChange(records.compactMap { UUID(uuidString: $0.id) })
        }
        let fingerprints = local.apply(records, of: kind)
        var changes = SyncAppliedChanges()
        if !fingerprints.isEmpty {
            switch kind {
            case .meal: changes.meals = Set(fingerprints.keys.compactMap { UUID(uuidString: $0) })
            case .manualDose, .penDose, .pen: changes.history = true
            default: changes.settings = true
            }
        }
        return (fingerprints, changes)
    }

    // MARK: Readings and Glooko Doses

    /// Uploads each month in time order, remembering how far it got, so a sync sends only new Readings
    /// and a broken upload resumes. A month that gained older Readings (a late Backfill) goes again whole;
    /// the server ignores what it already has.
    private func uploadReadings(_ client: SyncClient) async throws {
        let history = history
        guard let earliest = await Task.detached(operation: { history.earliestReadingDate() }).value else { return }
        let oldBefore = Int(now().addingTimeInterval(-Self.downloadOverlap).timeIntervalSince1970)
        for month in MonthKey.covering(earliest...max(earliest, now())) {
            let readings = await Task.detached(operation: { history.readings(in: month.interval) }).value.map(WireReading.init)
            let key = month.description
            var uploaded = state?.readingsUploaded[key] ?? MonthUpload()
            let alreadyThere = readings.partitioningIndex { $0.t > uploaded.last }
            guard alreadyThere != readings.count || uploaded.count != readings.count else { continue }
            if alreadyThere != uploaded.count { uploaded = MonthUpload() }
            var start = uploaded.count
            while start < readings.count {
                let batch = Array(readings[start..<min(start + readingBatchSize, readings.count)])
                try await client.upload(readings: batch)
                start += batch.count
                uploaded = MonthUpload(count: start, last: batch.last!.t)
                state?.readingsUploaded[key] = uploaded
                announceUpload(of: batch.map(\.t).filter { $0 < oldBefore }, in: key)
                save()
            }
        }
    }

    /// Sends each changed month whole, its deleted Glooko Doses as tombstones, so other devices drop them too.
    private func uploadGlookoDoses(_ client: SyncClient) async throws {
        let history = history
        let byMonth = await Task.detached(operation: { Self.glookoDoseMonths(history) }).value
        let oldBefore = Int(now().addingTimeInterval(-Self.doseDownloadOverlap).timeIntervalSince1970)
        for key in byMonth.keys.sorted() {
            let wire = byMonth[key]!
            let fingerprint = doseMonthFingerprint(wire)
            guard state?.dosesUploaded[key] != fingerprint else { continue }
            for start in stride(from: 0, to: wire.count, by: 1000) {
                try await client.upload(doses: Array(wire[start..<min(start + 1000, wire.count)]))
            }
            state?.dosesUploaded[key] = fingerprint
            announceUpload(of: wire.map(\.t).filter { $0 < oldBefore }, in: key, evenIfCovered: true)
            save()
        }
    }

    private nonisolated static func glookoDoseMonths(_ history: HistoryStore) -> [String: [WireDose]] {
        let live = history.allDoses().filter(\.isFromGlooko).compactMap { try? WireDose($0) }
        let deleted = history.doseDeletions().filter(\.isFromGlooko).map(WireDose.init(deleted:))
        return Dictionary(grouping: live + deleted) { MonthKey(Date(timeIntervalSince1970: TimeInterval($0.t))).description }
            .mapValues { $0.sorted { $0.id < $1.id } }
    }

    private func doseMonthFingerprint(_ wire: [WireDose]) -> String {
        syncFingerprint(.array(wire.map { .array([.string($0.id), $0.isDeleted ? .bool(true) : $0.payload]) }))
    }

    /// Other devices only look back a little for new History, so uploading older data leaves a
    /// `historyUpload` record (one per device and month, its range growing) telling them to fetch it.
    /// A re-sent Dose month may delete or change Doses already announced, so it is announced again.
    private func announceUpload(of times: [Int], in month: String, evenIfCovered: Bool = false) {
        guard var state, let first = times.min(), let last = times.max() else { return }
        let previous = state.announced[month]
        let range = HistoryRange(from: min(first, previous?.from ?? first), to: max(last, previous?.to ?? last))
        guard range != previous || evenIfCovered, let payload = try? JSONValue(encoding: range) else { return }
        state.announced[month] = range
        state.lastAnnouncement = max(SyncStamp(date: now()), state.lastAnnouncement + 1)
        state.enqueue(SyncChange(
            kind: HistoryRange.kind,
            id: "\(state.deviceId.uuidString)/\(month)",
            updatedAt: state.lastAnnouncement,
            deleted: false,
            payload: payload
        ))
        self.state = state
    }

    /// Readings and Doses other devices uploaded: the last 90 days on the first sync, then what came
    /// since with a short overlap (longer once a day), plus every range another device announced.
    private func downloadHistory(_ client: SyncClient) async throws {
        guard let state else { return }
        let date = now()
        let nowSeconds = Int(date.timeIntervalSince1970)
        let isDeep = state.lastDeepDownload.map { date.timeIntervalSince($0) >= Self.deepDownloadInterval } ?? true
        let firstFrom = nowSeconds - Int(Self.historyDays)
        let readingsOverlap = Int(isDeep ? Self.deepDownloadOverlap : Self.downloadOverlap)
        var changed = false

        changed = try await downloadReadings(client, from: state.readingsDownloadedThrough.map { $0 - readingsOverlap } ?? firstFrom, to: nowSeconds + 3600) || changed
        self.state?.readingsDownloadedThrough = nowSeconds
        save()
        changed = try await downloadDoses(client, from: state.dosesDownloadedThrough.map { $0 - Int(Self.doseDownloadOverlap) } ?? firstFrom, to: nowSeconds + 3600) || changed
        self.state?.dosesDownloadedThrough = nowSeconds
        if isDeep { self.state?.lastDeepDownload = date }
        save()

        while let range = self.state?.pendingDownloads.first {
            changed = try await downloadReadings(client, from: range.from, to: range.to) || changed
            changed = try await downloadDoses(client, from: range.from, to: range.to) || changed
            self.state?.pendingDownloads.removeFirst()
            save()
        }
        if changed { onRemoteChanges(SyncAppliedChanges(history: true)) }
    }

    private func downloadReadings(_ client: SyncClient, from: Int, to: Int) async throws -> Bool {
        var changed = false
        var after: Int?
        while true {
            let page = try await client.readings(from: from, to: to, after: after)
            changed = storeDownloaded(page.readings.map(\.reading)) || changed
            guard page.hasMore == true, let last = page.readings.last?.t, last > after ?? Int.min else { return changed }
            after = last
        }
    }

    private func downloadDoses(_ client: SyncClient, from: Int, to: Int) async throws -> Bool {
        var changed = false
        var after: Int?
        while true {
            let page = try await client.doses(from: from, to: to, after: after)
            changed = storeDownloaded(page.doses) || changed
            // `after` is exclusive on whole seconds, so step back one in case a page split a second.
            guard page.hasMore == true, let last = page.doses.last?.t, last - 1 > after ?? Int.min else { return changed }
            after = last - 1
        }
    }

    /// What came from the server is on the server: a month that was fully uploaded stays so,
    /// and is neither sent back nor announced again. What counts as uploaded is worked out from the
    /// month as it was plus the download, never read back from the store, because a Glooko sync
    /// writes to History at the same time and its Readings and Doses are not on the server yet.
    private func storeDownloaded(_ readings: [Reading]) -> Bool {
        var changed = false
        for (month, group) in Dictionary(grouping: readings, by: { MonthKey($0.timestamp) }) {
            let key = month.description
            var known = history.readings(in: month.interval)
            let uploaded = state?.readingsUploaded[key] ?? MonthUpload()
            let wasUploaded = uploaded.count == known.count && (known.last.map { WireReading($0).t } ?? Int.min) == uploaded.last
            guard history.append(readings: group) > 0 else { continue }
            changed = true
            guard wasUploaded else { continue }
            for reading in group { insertReading(reading, into: &known) }
            state?.readingsUploaded[key] = MonthUpload(count: known.count, last: known.last.map { WireReading($0).t } ?? Int.min)
        }
        return changed
    }

    /// A month changed here since its last upload is about to be sent whole, so it keeps its own copy of
    /// every Dose it knows (live or deleted) and only gains new ones; a deletion from elsewhere still applies.
    private func storeDownloaded(_ wire: [WireDose]) -> Bool {
        guard !wire.isEmpty else { return false }
        let beforeMonths = Self.glookoDoseMonths(history)
        let before = beforeMonths.mapValues(doseMonthFingerprint)
        let monthOf = { (dose: WireDose) in MonthKey(Date(timeIntervalSince1970: TimeInterval(dose.t))).description }
        let isOwnedHere = { (dose: WireDose) -> Bool in
            let key = monthOf(dose)
            return before[key] != self.state?.dosesUploaded[key] && beforeMonths[key]?.contains { $0.id == dose.id } == true
        }
        let doses = wire
            .filter { !$0.isDeleted && !isOwnedHere($0) }
            .compactMap { try? $0.payload.decode(InsulinDose.self) }
            .filter(\.isFromGlooko)
        let deletedIds = Set(wire.filter(\.isDeleted).map(\.id))
        var changed = history.append(doses: doses) > 0
        if !deletedIds.isEmpty {
            for dose in history.allDoses() where dose.isFromGlooko && deletedIds.contains(dose.id) {
                history.delete(dose: dose)
                changed = true
            }
        }
        guard changed else { return false }
        var known = beforeMonths.mapValues { month in Dictionary(month.map { ($0.id, $0) }) { $1 } }
        for dose in doses {
            guard let stored = try? WireDose(dose) else { continue }
            known[monthOf(stored), default: [:]][stored.id] = stored
        }
        for key in Array(known.keys) {
            for (id, dose) in known[key]! where deletedIds.contains(id) && !dose.isDeleted {
                known[key]![id] = WireDose(id: id, t: dose.t, payload: .object([:]), deleted: true)
            }
        }
        for (key, month) in known where state?.dosesUploaded[key] == before[key] {
            state?.dosesUploaded[key] = doseMonthFingerprint(month.values.sorted { $0.id < $1.id })
        }
        return true
    }
}

extension SyncState {
    mutating func enqueue(_ change: SyncChange) {
        outbox.removeAll { $0.kind == change.kind && $0.id == change.id }
        outbox.append(change)
    }
}

extension SyncAppliedChanges {
    mutating func merge(_ other: SyncAppliedChanges) {
        meals.formUnion(other.meals)
        history = history || other.history
        settings = settings || other.settings
        glooko = glooko || other.glooko
    }
}
#endif
