import Foundation

public protocol MealStore: Sendable {
    func load() -> [Meal]
    func save(_ meals: [Meal])
    /// Meals the user deleted here, kept until Sync has passed each deletion on.
    func deletedIds() -> Set<UUID>
    func setDeletedIds(_ ids: Set<UUID>)
}

extension MealStore {
    /// Replaces the Meal with the same id, or adds it. Returns every Meal, oldest first.
    @discardableResult
    public func upsert(_ meal: Meal) -> [Meal] {
        let meals = (load().filter { $0.id != meal.id } + [meal]).sorted { $0.timestamp < $1.timestamp }
        save(meals)
        let deleted = deletedIds()
        if deleted.contains(meal.id) { setDeletedIds(deleted.subtracting([meal.id])) }
        return meals
    }

    @discardableResult
    public func delete(id: UUID) -> [Meal] {
        let meals = load().filter { $0.id != id }
        // Recorded first, so an app kill in between leaves a note Sync ignores rather than a Meal it restores.
        setDeletedIds(deletedIds().union([id]))
        save(meals)
        return meals
    }
}

/// Meals live in the App Group suite so the Mac panel and the widget can read what the phone logged.
public final class UserDefaultsMealStore: MealStore, @unchecked Sendable {
    private static let key = "shared.meals"
    private static let deletedKey = "shared.meals.deleted"
    private static let unreadableKey = "shared.meals.unreadable"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .sugarbarShared) {
        self.defaults = defaults
    }

    /// A Meal that does not decode is left out, not allowed to hide the others.
    public func load() -> [Meal] {
        storedElements().compactMap(\.meal)
    }

    /// Stored Meals this version cannot read are written back untouched.
    public func save(_ meals: [Meal]) {
        let kept = Set(meals.map(\.id.uuidString))
        let unreadable = storedElements().filter { $0.meal == nil && !($0.id.map(kept.contains) ?? false) }
        guard let data = try? JSONEncoder().encode(meals.map { StoredMeal(meal: $0, raw: .null) } + unreadable) else { return }
        if let old = defaults.data(forKey: Self.key), (try? JSONDecoder().decode([StoredMeal].self, from: old)) == nil {
            defaults.set(old, forKey: Self.unreadableKey)
        }
        defaults.set(data, forKey: Self.key)
    }

    public func deletedIds() -> Set<UUID> {
        Set((defaults.stringArray(forKey: Self.deletedKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    public func setDeletedIds(_ ids: Set<UUID>) {
        defaults.set(ids.map(\.uuidString).sorted(), forKey: Self.deletedKey)
    }

    private func storedElements() -> [StoredMeal] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([StoredMeal].self, from: data)) ?? []
    }
}

private struct StoredMeal: Codable {
    let meal: Meal?
    let raw: JSONValue

    init(meal: Meal?, raw: JSONValue) {
        self.meal = meal
        self.raw = raw
    }

    init(from decoder: Decoder) throws {
        meal = try? Meal(from: decoder)
        raw = meal == nil ? try JSONValue(from: decoder) : .null
    }

    func encode(to encoder: Encoder) throws {
        if let meal { try meal.encode(to: encoder) } else { try raw.encode(to: encoder) }
    }

    var id: String? {
        guard case let .object(fields) = raw, case let .string(id)? = fields["id"] else { return nil }
        return id
    }
}

public final class InMemoryMealStore: MealStore, @unchecked Sendable {
    private let lock = NSLock()
    private var meals: [Meal] = []
    private var deleted: Set<UUID> = []

    public init() {}

    public func deletedIds() -> Set<UUID> {
        lock.withLock { deleted }
    }

    public func setDeletedIds(_ ids: Set<UUID>) {
        lock.withLock { deleted = ids }
    }

    public func load() -> [Meal] {
        lock.withLock { meals }
    }

    public func save(_ meals: [Meal]) {
        lock.withLock { self.meals = meals }
    }
}
