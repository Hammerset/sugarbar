import Foundation

/// A record of the user's own that is kept as a list and synced one by one: a Food or a Context Note.
public protocol PersonalRecord: Codable, Equatable, Sendable, Identifiable where ID == UUID {
    static var storageKey: String { get }
    var createdAt: Date { get }
}

extension Food: PersonalRecord {
    public static let storageKey = "shared.foods"
}

extension ContextNote: PersonalRecord {
    public static let storageKey = "shared.contextNotes"
}

/// Keeps records beside the Meals, in the same defaults domain and behind the same write gate; in memory without one.
public final class RecordStore<Record: PersonalRecord>: @unchecked Sendable {
    private let defaults: UserDefaults?
    private let gate: StoreWriteGate
    private let lock = NSRecursiveLock()
    private var memory: [StoredRecord<Record>] = []
    private var memoryDeleted: Set<UUID> = []

    public init(defaults: UserDefaults? = nil, gate: StoreWriteGate = StoreWriteGate()) {
        self.defaults = defaults
        self.gate = gate
    }

    /// A record that does not decode is left out, not allowed to hide the others.
    public func load() -> [Record] {
        lock.withLock { stored().compactMap(\.record) }
    }

    /// Stored records this version cannot read are written back untouched.
    public func save(_ records: [Record]) {
        lock.withLock {
            guard gate.isOpen else { return }
            let kept = Set(records.map(\.id.uuidString))
            let unreadable = stored().filter { $0.record == nil && !($0.id.map(kept.contains) ?? false) }
            let all = records.map { StoredRecord(record: $0) } + unreadable
            guard let defaults else { return memory = all }
            guard let data = try? JSONEncoder().encode(all) else { return }
            defaults.set(data, forKey: Record.storageKey)
        }
    }

    /// Records the user deleted here, kept until Sync has passed each deletion on.
    public func deletedIds() -> Set<UUID> {
        lock.withLock {
            guard let defaults else { return memoryDeleted }
            return Set((defaults.stringArray(forKey: Record.storageKey + ".deleted") ?? []).compactMap(UUID.init(uuidString:)))
        }
    }

    public func setDeletedIds(_ ids: Set<UUID>) {
        lock.withLock {
            guard gate.isOpen else { return }
            guard let defaults else { return memoryDeleted = ids }
            defaults.set(ids.map(\.uuidString).sorted(), forKey: Record.storageKey + ".deleted")
        }
    }

    @discardableResult
    public func upsert(_ record: Record) -> [Record] {
        lock.withLock {
            save(load().filter { $0.id != record.id } + [record])
            let deleted = deletedIds()
            if deleted.contains(record.id) { setDeletedIds(deleted.subtracting([record.id])) }
            return load()
        }
    }

    @discardableResult
    public func delete(id: UUID) -> [Record] {
        lock.withLock {
            // Recorded first, so an app kill in between leaves a note Sync ignores rather than a record it restores.
            setDeletedIds(deletedIds().union([id]))
            save(load().filter { $0.id != id })
            return load()
        }
    }

    private func stored() -> [StoredRecord<Record>] {
        guard let defaults else { return memory }
        guard let data = defaults.data(forKey: Record.storageKey) else { return [] }
        return (try? JSONDecoder().decode([StoredRecord<Record>].self, from: data)) ?? []
    }
}

public typealias FoodStore = RecordStore<Food>
public typealias ContextNoteStore = RecordStore<ContextNote>

private struct StoredRecord<Record: PersonalRecord>: Codable {
    let record: Record?
    let raw: JSONValue

    init(record: Record) {
        self.record = record
        raw = .null
    }

    init(from decoder: Decoder) throws {
        record = try? Record(from: decoder)
        raw = record == nil ? try JSONValue(from: decoder) : .null
    }

    func encode(to encoder: Encoder) throws {
        if let record { try record.encode(to: encoder) } else { try raw.encode(to: encoder) }
    }

    var id: String? {
        guard case let .object(fields) = raw, case let .string(id)? = fields["id"] else { return nil }
        return id
    }
}
