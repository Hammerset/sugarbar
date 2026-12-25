#if canImport(CryptoKit)
import CryptoKit
import Foundation

struct LocalRecord {
    let payload: JSONValue
    let fingerprint: String
    /// When the thing itself happened, for a first sync of data that predates sync.
    let timestamp: Date?
}

func syncFingerprint(_ payload: JSONValue) -> String {
    SHA256.hash(data: Data(payload.canonicalText.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// A remote change ready to apply: nil payload is a deletion.
struct RemoteRecord {
    let id: String
    let payload: JSONValue?
}

/// Reads and writes the records the engine syncs, in the app's own stores.
struct SyncLocalRecords {
    let meals: MealStore
    let foods: FoodStore
    let notes: ContextNoteStore
    let history: HistoryStore
    let settings: SettingsStore

    func records(of kind: SyncKind) -> [String: LocalRecord] {
        switch kind {
        case .meal:
            return Dictionary(meals.load().compactMap { meal in record(meal, timestamp: meal.timestamp).map { (meal.id.uuidString, $0) } }) { $1 }
        case .manualDose:
            return Dictionary(history.allDoses().filter(\.isManual).compactMap { dose in record(dose, timestamp: dose.timestamp).map { (dose.id, $0) } }) { $1 }
        case .penDose:
            // No own time: two phones that scanned the same pen would give their copies the same stamp, and neither would take the other's.
            return Dictionary(history.allDoses().filter(\.isScanned).compactMap { dose in record(dose, timestamp: nil).map { (dose.id, $0) } }) { $1 }
        case .pen:
            return Dictionary(history.pens().compactMap { pen in record(pen, timestamp: nil).map { (pen.serial, $0) } }) { $1 }
        case .food: return personalRecords(foods)
        case .contextNote: return personalRecords(notes)
        default:
            guard let record = settingsRecord(kind, of: settings.load()) else { return [:] }
            return [SyncKind.settingsRecordId: record]
        }
    }

    /// Applies remote records of one kind and returns the local fingerprint of each afterwards (nil when gone).
    /// Records that do not decode are left out of the result, and untouched.
    func apply(_ remote: [RemoteRecord], of kind: SyncKind) -> [String: String?] {
        switch kind {
        case .meal: applyMeals(remote)
        case .manualDose: applyDoses(remote, isKind: \.isManual) { _, remote in remote }
        case .penDose: applyDoses(remote, isKind: \.isScanned, merge: mergedPenDose)
        case .pen: applyPens(remote)
        case .food: applyPersonal(remote, to: foods)
        case .contextNote: applyPersonal(remote, to: notes)
        default: applySettings(remote, of: kind)
        }
    }

    func defaultFingerprint(of kind: SyncKind) -> String? {
        settingsRecord(kind, of: .default)?.fingerprint
    }

    /// Ids of this kind the user deleted on this device. Anything else that is missing was lost, not deleted.
    func deletedIds(of kind: SyncKind) -> Set<String> {
        switch kind {
        case .meal: Set(meals.deletedIds().map(\.uuidString))
        case .manualDose: Set(history.doseDeletions().filter(\.isManual).map(\.id))
        case .penDose: Set(history.doseDeletions().filter(\.isScanned).map(\.id))
        case .food: Set(foods.deletedIds().map(\.uuidString))
        case .contextNote: Set(notes.deletedIds().map(\.uuidString))
        default: []
        }
    }

    func forgetDeleted(_ ids: [SyncKind: Set<String>]) {
        func remaining(_ kind: SyncKind, of deleted: Set<UUID>) -> Set<UUID>? {
            guard let passedOn = ids[kind], !passedOn.isEmpty else { return nil }
            return deleted.filter { !passedOn.contains($0.uuidString) }
        }
        if let left = remaining(.meal, of: meals.deletedIds()) { meals.setDeletedIds(left) }
        if let left = remaining(.food, of: foods.deletedIds()) { foods.setDeletedIds(left) }
        if let left = remaining(.contextNote, of: notes.deletedIds()) { notes.setDeletedIds(left) }
    }

    func hasStoredSettings(of kind: SyncKind) -> Bool {
        switch kind {
        case .thresholds: settings.hasStored(.thresholds)
        case .therapy: settings.hasStored(.therapy)
        case .dosing: settings.hasStored(.dosing)
        case .alerts: settings.hasStored(.alerts)
        case .therapyLearning: settings.hasStored(.therapyLearning)
        case .therapyProposal: settings.hasStored(.therapyProposal)
        case .meal, .manualDose, .penDose, .pen, .food, .contextNote: true
        }
    }

    private func record<T: Encodable>(_ value: T, timestamp: Date?) -> LocalRecord? {
        guard let payload = try? JSONValue(encoding: value) else { return nil }
        return LocalRecord(payload: payload, fingerprint: syncFingerprint(payload), timestamp: timestamp)
    }

    private func settingsRecord(_ kind: SyncKind, of settings: Settings) -> LocalRecord? {
        switch kind {
        case .thresholds: record(settings.thresholds, timestamp: nil)
        case .therapy: record(settings.therapy, timestamp: nil)
        case .dosing: record(settings.dosing, timestamp: nil)
        case .alerts: record(settings.alerts, timestamp: nil)
        case .therapyLearning: record(settings.therapyLearning, timestamp: nil)
        case .therapyProposal: record(TherapyProposalRecord(proposal: settings.therapyProposal), timestamp: nil)
        case .meal, .manualDose, .penDose, .pen, .food, .contextNote: nil
        }
    }

    private func applyMeals(_ remote: [RemoteRecord]) -> [String: String?] {
        var byId = Dictionary(meals.load().map { ($0.id, $0) }) { $1 }
        var touched: [UUID: String] = [:]
        var restored: [UUID: String] = [:]
        for record in remote {
            guard let id = UUID(uuidString: record.id) else { continue }
            restored[id] = nil
            if let payload = record.payload {
                guard let meal = try? payload.decode(Meal.self), meal.id == id else { continue }
                if meal.foods == nil, let local = byId[id], local.foods?.isEmpty == false {
                    // Edited by an app version that does not know Foods. They are kept, and the fingerprint
                    // of what arrived makes the next scan send the whole Meal back.
                    byId[id] = meal.withFoods(of: local)
                    restored[id] = self.record(meal, timestamp: nil)?.fingerprint
                } else {
                    byId[id] = meal
                }
            } else {
                byId[id] = nil
            }
            touched[id] = record.id
        }
        guard !touched.isEmpty else { return [:] }
        meals.save(byId.values.sorted { $0.timestamp < $1.timestamp })
        let stored = Dictionary(meals.load().map { ($0.id, $0) }) { $1 }
        return Dictionary(touched.map { id, remoteId in (remoteId, restored[id] ?? stored[id].flatMap { self.record($0, timestamp: nil)?.fingerprint }) }) { $1 }
    }

    private func personalRecords<Record>(_ store: RecordStore<Record>) -> [String: LocalRecord] {
        Dictionary(store.load().compactMap { item in record(item, timestamp: item.createdAt).map { (item.id.uuidString, $0) } }) { $1 }
    }

    private func applyPersonal<Record>(_ remote: [RemoteRecord], to store: RecordStore<Record>) -> [String: String?] {
        var byId = Dictionary(store.load().map { ($0.id, $0) }) { $1 }
        var touched: [UUID: String] = [:]
        for record in remote {
            guard let id = UUID(uuidString: record.id) else { continue }
            if let payload = record.payload {
                guard let item = try? payload.decode(Record.self), item.id == id else { continue }
                byId[id] = item
            } else {
                byId[id] = nil
            }
            touched[id] = record.id
        }
        guard !touched.isEmpty else { return [:] }
        store.save(byId.values.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) })
        let stored = Dictionary(store.load().map { ($0.id, $0) }) { $1 }
        return Dictionary(touched.map { id, remoteId in (remoteId, stored[id].flatMap { self.record($0, timestamp: nil)?.fingerprint }) }) { $1 }
    }

    /// The fingerprint is that of the remote copy even when a merge kept something of this device's,
    /// so the next scan finds the difference and sends the merged copy back.
    private func applyDoses(_ remote: [RemoteRecord], isKind: (InsulinDose) -> Bool, merge: (InsulinDose, InsulinDose) -> InsulinDose) -> [String: String?] {
        var local = Dictionary(history.allDoses().filter(isKind).map { ($0.id, $0) }) { $1 }
        var result: [String: String?] = [:]
        for record in remote {
            if let payload = record.payload {
                guard let dose = try? payload.decode(InsulinDose.self), isKind(dose), dose.id == record.id else { continue }
                let kept = local[record.id].map { merge($0, dose) } ?? dose
                if let old = local[record.id] { history.replace(old, with: kept) } else { history.append(doses: [kept]) }
                local[record.id] = kept
                result[record.id] = self.record(dose, timestamp: nil)?.fingerprint
            } else {
                if let old = local[record.id] { history.delete(dose: old) }
                local[record.id] = nil
                result[record.id] = .some(nil)
            }
        }
        return result
    }

    private func applyPens(_ remote: [RemoteRecord]) -> [String: String?] {
        var result: [String: String?] = [:]
        for record in remote {
            guard let pen = try? record.payload?.decode(Pen.self), pen.serial == record.id else { continue }
            history.save(pen: history.pen(serial: pen.serial)?.merged(with: pen) ?? pen)
            result[record.id] = self.record(pen, timestamp: nil)?.fingerprint
        }
        return result
    }

    private func applySettings(_ remote: [RemoteRecord], of kind: SyncKind) -> [String: String?] {
        guard let record = remote.last(where: { $0.id == SyncKind.settingsRecordId }), let payload = record.payload else { return [:] }
        guard let updated = settings.load().replacing(kind, with: payload) else { return [:] }
        settings.save(updated)
        return [record.id: settingsRecord(kind, of: settings.load())?.fingerprint]
    }
}
#endif
