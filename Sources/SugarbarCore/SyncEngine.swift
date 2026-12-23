#if canImport(CryptoKit)
import Foundation

public struct SyncStatus: Equatable, Sendable {
    public var lastSync: Date?
    public var pendingCount: Int
    public var lastError: String?
    /// The Sync Server is too old to take pen scans: they stay on this device until it is updated.
    public var serverLacksPens: Bool
    /// Settings changed here that the server does not have yet.
    public var pendingSettings: [SyncKind]
    /// Settings that differ from the server's and need the user to pick.
    public var conflicts: [SettingsConflict]

    public init(
        lastSync: Date? = nil, pendingCount: Int = 0, lastError: String? = nil, serverLacksPens: Bool = false,
        pendingSettings: [SyncKind] = [], conflicts: [SettingsConflict] = []
    ) {
        self.lastSync = lastSync
        self.pendingCount = pendingCount
        self.lastError = lastError
        self.serverLacksPens = serverLacksPens
        self.pendingSettings = pendingSettings
        self.conflicts = conflicts
    }
}

/// What a sync changed on this device, so the app can refresh what depends on it.
public struct SyncAppliedChanges: Equatable, Sendable {
    public var meals: Set<UUID> = []
    public var history = false
    public var settings = false
    public var glooko = false
    /// Foods or Context Notes.
    public var personal = false

    public init(meals: Set<UUID> = [], history: Bool = false, settings: Bool = false, glooko: Bool = false, personal: Bool = false) {
        self.meals = meals
        self.history = history
        self.settings = settings
        self.glooko = glooko
        self.personal = personal
    }

    public var isEmpty: Bool { meals.isEmpty && !history && !settings && !glooko && !personal }
}

/// Local-first sync with a Sync Server. Local edits are found by comparing each record with what this
/// device last synced (so every write path is covered), queued in a durable outbox, and pushed with
/// `POST /v1/sync`, which also pulls everything after the cursor. Latest `updatedAt` wins per record,
/// except for settings: there the server's copy is the one that counts, a change says which version it was
/// made from, and two changes made apart are merged or put to the user, never dropped silently.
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

    static let historyDays: TimeInterval = 90 * 86400
    static let downloadOverlap: TimeInterval = 3 * 3600
    static let deepDownloadOverlap: TimeInterval = 3 * 86400
    static let doseDownloadOverlap: TimeInterval = 3 * 86400
    static let deepDownloadInterval: TimeInterval = 86400

    public init(
        configuration: @escaping () -> SyncConfiguration?,
        stateStore: SyncStateStore,
        meals: MealStore,
        foods: FoodStore,
        notes: ContextNoteStore,
        history: HistoryStore,
        settings: SettingsStore,
        transport: HTTPTransport,
        now: @escaping () -> Date = Date.init,
        recordBatchSize: Int = 200,
        readingBatchSize: Int = SyncClient.pageLimit
    ) {
        self.configuration = configuration
        self.stateStore = stateStore
        self.local = SyncLocalRecords(meals: meals, foods: foods, notes: notes, history: history, settings: settings)
        self.history = history
        self.transport = transport
        self.now = now
        self.recordBatchSize = recordBatchSize
        self.readingBatchSize = readingBatchSize
    }

    public var status: SyncStatus {
        let state = state ?? stateStore.load()
        let conflicts = state?.settingsConflicts ?? [:]
        return SyncStatus(
            lastSync: state?.lastSync, pendingCount: state?.pendingCount ?? 0, lastError: state?.lastError, serverLacksPens: state?.serverLacksPens ?? false,
            pendingSettings: SyncKind.allCases.filter { kind in
                kind.isSettings && conflicts[kind] == nil && state?.outbox.contains { $0.kind == kind.rawValue } == true
            },
            conflicts: SyncKind.allCases.compactMap { conflicts[$0] }
        )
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
            if state?.sendable.isEmpty == false { try await exchangeRecords(client) }
            state?.lastSync = now()
            state?.lastError = nil
            save()
        } catch {
            state?.lastError = error.sugarbarMessage
            // A server put back to an older version refuses kinds it took before; it has to name them again.
            if case SyncError.server(status: 400, _) = error { state?.serverKinds = nil }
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
        local.forgetDeleted(passedOn)
    }

    /// A record is deleted elsewhere only when the user deleted it here. One that is merely missing
    /// (a wiped, torn or unreadable store) is fetched again from the server, as is a settings section
    /// that reads as defaults because nothing is stored for it. Returns the deletions now queued.
    private func scan() -> [SyncKind: Set<String>] {
        guard var state else { return [:] }
        let stamp = SyncStamp(date: now())
        var stale: [SyncKind: [RemoteRecord]] = [:]
        var passedOn: [SyncKind: Set<String>] = [:]
        var lostSomething = false
        let settingsWiped = state.settingsMarker != nil && local.settings.syncMarker() != state.settingsMarker
        for kind in SyncKind.allCases {
            let records = local.records(of: kind)
            var entries = state.index[kind] ?? [:]
            let isFirstScan = !state.scannedKinds.contains(kind)
            if isFirstScan, state.hasPulledEverything {
                // This version is the first here to know the kind: records of it that came by earlier were skipped.
                lostSomething = true
                state.hasPulledEverything = false
            }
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
                    var edited = entry
                    if kind.isSettings { edited.confirmed = state.confirmedVersion(of: kind) }
                    edited.updatedAt = updatedAt
                    edited.fingerprint = record.fingerprint
                    edited.deleted = false
                    edited.lost = nil
                    entries[id] = edited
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
                passedOn[kind] = deletedHere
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
            guard let entry = state.index[kind]?[id], entry.updatedAt == nil, state.settingsConflicts?[kind] == nil,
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
            noteSent(batch)
            let response = try await client.sync(SyncRequest(deviceId: state.deviceId.uuidString, cursor: state.cursor, changes: batch))
            let refused = refusals(of: batch, in: response)
            self.state?.outbox.removeAll { queued in
                batch.contains { $0.kind == queued.kind && $0.id == queued.id && $0.updatedAt == queued.updatedAt }
                    && !refused.contains { $0.kind == queued.kind && $0.id == queued.id }
            }
            if let kinds = response.kinds { self.state?.serverKinds = Set(kinds) }
            for change in batch where !refused.contains(where: { $0.kind == change.kind }) {
                if let kind = SyncKind(rawValue: change.kind), kind.isSettings { confirm(kind, change.updatedAt, change.payload) }
            }
            var received = SyncAppliedChanges()
            for change in refused {
                if let kind = SyncKind(rawValue: change.kind) { received.merge(receiveSettings(change, of: kind, wasRefused: true)) }
            }
            if !received.isEmpty { onRemoteChanges(received) }
            applyRemote(response.changes)
            let current = self.state?.cursor ?? 0
            // A scan that found lost records while the request was out has already moved the cursor back.
            let startsOver = (response.reset == true && state.cursor > 0) || current < state.cursor
            self.state?.cursor = startsOver ? 0 : max(response.cursor, current)
            save()
            guard startsOver || response.hasMore || !(self.state?.sendable.isEmpty ?? true) else { return }
        }
    }

    private func requestBatch(from state: SyncState) throws -> [SyncChange] {
        var batch = state.sendable.prefix(recordBatchSize).map { queued in
            guard let kind = SyncKind(rawValue: queued.kind), kind.isSettings else { return queued }
            var change = queued
            change.base = state.index[kind]?[queued.id]?.confirmed ?? 0
            return change
        }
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
            if kind.isSettings {
                applied.merge(receiveSettings(change, of: kind, wasRefused: false))
                continue
            }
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

    // MARK: Settings

    /// Kept before the request leaves: with its answer lost, only this tells our own change from another device's.
    private func noteSent(_ batch: [SyncChange]) {
        var noted = false
        for change in batch {
            guard let kind = SyncKind(rawValue: change.kind), kind.isSettings, var entry = state?.index[kind]?[change.id] else { continue }
            let sent = entry.sent ?? []
            guard !sent.contains(change.updatedAt) else { continue }
            entry.sent = Array((sent + [change.updatedAt]).suffix(20))
            state?.index[kind]?[change.id] = entry
            noted = true
        }
        if noted { save() }
    }

    /// The server's version of every settings change in `batch` it did not take. A server from before
    /// `base` does not say, but then its answer carries a version other than the one just sent.
    private func refusals(of batch: [SyncChange], in response: SyncResponse) -> [SyncChange] {
        batch.compactMap { sent in
            guard SyncKind(rawValue: sent.kind)?.isSettings == true else { return nil }
            func isSame(_ change: SyncChange) -> Bool { change.kind == sent.kind && change.id == sent.id }
            return response.refused?.first(where: isSame)
                ?? response.changes.first { isSame($0) && $0.updatedAt != sent.updatedAt }
        }
    }

    /// The local copy now comes from the server's version `stamp`.
    private func confirm(_ kind: SyncKind, _ stamp: SyncStamp, _ payload: JSONValue?) {
        let id = SyncKind.settingsRecordId
        var entry = state?.index[kind]?[id] ?? SyncIndexEntry(updatedAt: nil, deleted: false, fingerprint: nil)
        entry.updatedAt = max(entry.updatedAt ?? stamp, stamp)
        entry.confirmed = stamp
        entry.confirmedPayload = payload
        entry.sent = nil
        state?.index[kind, default: [:]][id] = entry
    }

    /// This device's version of a section, when it holds something the server has not confirmed.
    private func unsyncedSettings(_ kind: SyncKind) -> LocalRecord? {
        let id = SyncKind.settingsRecordId
        let entry = state?.index[kind]?[id]
        guard entry?.isLost != true, let record = local.records(of: kind)[id] else { return nil }
        if state?.outbox.contains(where: { $0.kind == kind.rawValue }) == true { return record }
        // Defaults are what an empty or unreadable store looks like, and never outrank real values.
        if record.fingerprint == local.defaultFingerprint(of: kind) { return nil }
        return entry?.updatedAt == nil || entry?.fingerprint != record.fingerprint ? record : nil
    }

    private func receiveSettings(_ change: SyncChange, of kind: SyncKind, wasRefused: Bool) -> SyncAppliedChanges {
        guard let state, change.id == SyncKind.settingsRecordId else { return SyncAppliedChanges() }
        let payload = change.deleted ? .null : change.payload ?? .null
        let entry = state.index[kind]?[change.id]
        if wasRefused {
            // Our own earlier version, stored although its answer was lost: the change goes again from there.
            // One refused by a version with its very own time met another device's change of the same moment.
            let queued = state.outbox.first { $0.kind == kind.rawValue }
            if entry?.sent?.contains(change.updatedAt) == true, queued?.updatedAt != change.updatedAt {
                confirm(kind, change.updatedAt, payload)
                return SyncAppliedChanges()
            }
        } else if entry?.isLost != true, let confirmed = state.confirmedVersion(of: kind), change.updatedAt <= confirmed {
            return SyncAppliedChanges()
        }
        guard let mine = unsyncedSettings(kind) else {
            return takeSettings(change, of: kind, payload: payload)
        }
        if mine.fingerprint == syncFingerprint(payload) {
            settle(kind, change, fingerprint: mine.fingerprint)
            return SyncAppliedChanges()
        }
        guard Settings.default.replacing(kind, with: payload) != nil,
              case let .use(merged) = mergeSettings(kind, base: entry?.confirmedPayload, local: mine.payload, remote: payload),
              Settings.default.replacing(kind, with: merged) != nil
        else {
            self.state?.settingsConflicts = (state.settingsConflicts ?? [:]).merging(
                [kind: SettingsConflict(kind: kind, updatedAt: change.updatedAt, payload: payload)]
            ) { $1 }
            return SyncAppliedChanges(settings: true)
        }
        return takeSettings(change, of: kind, payload: merged)
    }

    /// Puts `payload` in place here, coming from the server's version `change`; what it adds to that version is sent back.
    private func takeSettings(_ change: SyncChange, of kind: SyncKind, payload: JSONValue) -> SyncAppliedChanges {
        var payload = payload
        if kind == .therapyLearning, let mine = local.records(of: kind)[change.id]?.payload,
           case let .use(merged) = mergeSettings(kind, base: mine, local: mine, remote: payload) {
            // An app from before `base` can send a Change Log without entries it never saw.
            payload = merged
        }
        let result = applyLocally([RemoteRecord(id: change.id, payload: payload)], of: kind)
        // Unreadable here: what this device has stays, and so does the version it came from.
        guard let stored = result.fingerprints[change.id] else { return SyncAppliedChanges() }
        settle(kind, change, fingerprint: stored)
        if let theirs = change.payload, syncFingerprint(theirs) != syncFingerprint(payload) {
            sendSettings(kind, payload)
        }
        return result.changes
    }

    private func settle(_ kind: SyncKind, _ change: SyncChange, fingerprint: String?) {
        confirm(kind, change.updatedAt, change.payload)
        state?.index[kind]?[change.id]?.updatedAt = change.updatedAt
        state?.index[kind]?[change.id]?.fingerprint = fingerprint
        // A section that did not stay stored is marked lost here, so the next scan does not start over for it.
        state?.index[kind]?[change.id]?.lost = fingerprint == nil ? true : nil
        state?.outbox.removeAll { $0.kind == kind.rawValue }
        state?.settingsConflicts?[kind] = nil
    }

    private func sendSettings(_ kind: SyncKind, _ payload: JSONValue) {
        let id = SyncKind.settingsRecordId
        let updatedAt = max(SyncStamp(date: now()), (state?.index[kind]?[id]?.updatedAt ?? 0) + 1)
        state?.index[kind]?[id]?.updatedAt = updatedAt
        state?.enqueue(SyncChange(kind: kind.rawValue, id: id, updatedAt: updatedAt, deleted: false, payload: payload))
    }

    /// The user's pick. The other values stay in the Change Log and as a Therapy Version.
    public func resolveConflict(_ kind: SyncKind, keeping choice: SettingsChoice) {
        guard let configuration = configuration() else { return }
        prepareState(for: configuration)
        let id = SyncKind.settingsRecordId
        guard let conflict = state?.settingsConflicts?[kind], let mine = local.records(of: kind)[id] else { return }
        let settings = local.settings.load()
        let server = settings.replacing(kind, with: conflict.payload)
        if choice == .server, server == nil { return }
        if kind == .therapy, let server {
            let kept = choice == .server ? server : settings
            var before = settings
            before.therapy = choice == .server ? settings.therapy : server.therapy
            local.settings.save(before.replacingTherapy(
                with: kept.therapy, at: now(),
                evidence: choice == .server ? "Server's values kept over this device's" : "This device's values kept over the server's"
            ))
        }
        let change = SyncChange(kind: kind.rawValue, id: id, updatedAt: conflict.updatedAt, deleted: false, payload: conflict.payload)
        switch choice {
        case .server:
            state?.settingsConflicts?[kind] = nil
            state?.outbox.removeAll { $0.kind == kind.rawValue }
            _ = takeSettings(change, of: kind, payload: conflict.payload)
        case .thisDevice:
            settle(kind, change, fingerprint: mine.fingerprint)
            sendSettings(kind, mine.payload)
        }
        scanAndSave()
        onRemoteChanges(SyncAppliedChanges(settings: true))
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
            case .food, .contextNote: changes.personal = true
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
    /// The server's version of a settings section that the local copy comes from. State from before this was
    /// kept knows it only while nothing is queued.
    func confirmedVersion(of kind: SyncKind) -> SyncStamp? {
        let entry = index[kind]?[SyncKind.settingsRecordId]
        return entry?.confirmed ?? (outbox.contains { $0.kind == kind.rawValue } ? nil : entry?.updatedAt)
    }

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
        personal = personal || other.personal
    }
}
#endif
