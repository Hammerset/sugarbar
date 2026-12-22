import Foundation

/// Nutrition figures, each nil while unknown. Unknown is never zero: a total with an unknown part is unknown.
public struct Nutrients: Codable, Equatable, Sendable {
    /// Available carbohydrate, without fibre, as European labels state it.
    public var carbsGrams: Double?
    public var fatGrams: Double?
    public var proteinGrams: Double?
    public var fibreGrams: Double?
    public var energyKcal: Double?

    public init(carbsGrams: Double? = nil, fatGrams: Double? = nil, proteinGrams: Double? = nil, fibreGrams: Double? = nil, energyKcal: Double? = nil) {
        self.carbsGrams = carbsGrams
        self.fatGrams = fatGrams
        self.proteinGrams = proteinGrams
        self.fibreGrams = fibreGrams
        self.energyKcal = energyKcal
    }

    static let fields: [(name: String, path: WritableKeyPath<Nutrients, Double?> & Sendable)] = [
        ("carbs", \.carbsGrams), ("fat", \.fatGrams), ("protein", \.proteinGrams), ("fibre", \.fibreGrams), ("energy", \.energyKcal),
    ]

    public func scaled(by factor: Double) -> Nutrients {
        var result = self
        for field in Self.fields { result[keyPath: field.path] = self[keyPath: field.path].map { $0 * factor } }
        return result
    }

    public static func total(_ parts: [Nutrients]) -> Nutrients {
        var result = Nutrients()
        guard !parts.isEmpty else { return result }
        for field in fields {
            let values = parts.compactMap { $0[keyPath: field.path] }
            if values.count == parts.count { result[keyPath: field.path] = values.reduce(0, +) }
        }
        return result
    }

    /// "45 g carbs · fat 7 g · protein 9 g", leaving out what is unknown; nil when nothing is known.
    public var line: String? {
        var parts: [String] = []
        if let carbsGrams { parts.append("\(formatTherapyNumber(carbsGrams)) g carbs") }
        if let fatGrams { parts.append("fat \(formatTherapyNumber(fatGrams)) g") }
        if let proteinGrams { parts.append("protein \(formatTherapyNumber(proteinGrams)) g") }
        if let fibreGrams { parts.append("fibre \(formatTherapyNumber(fibreGrams)) g") }
        if let energyKcal { parts.append("\(formatGrams(energyKcal)) kcal") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var unknownNames: [String] { Self.fields.filter { self[keyPath: $0.path] == nil }.map(\.name) }
}

public enum FoodUnit: String, Codable, Sendable, CaseIterable {
    case portion, gram
}

public struct FoodAmount: Codable, Equatable, Sendable {
    public var value: Double
    public var unit: FoodUnit

    public init(_ value: Double, _ unit: FoodUnit) {
        self.value = value
        self.unit = unit
    }

    public var label: String {
        switch unit {
        case .gram: "\(formatTherapyNumber(value)) g"
        case .portion: value == 1 ? "1 portion" : "\(formatTherapyNumber(value)) portions"
        }
    }
}

/// What a Food's figures are for.
public enum FoodBasis: String, Codable, Sendable, CaseIterable {
    case portion, per100g

    public var label: String { self == .portion ? "Per portion" : "Per 100 g" }
}

/// Something the user eats, remembered for the next time.
public struct Food: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var aliases: [String]
    public var basis: FoodBasis
    public var nutrients: Nutrients
    /// What the usual portion is, e.g. "1 bowl".
    public var portionName: String?
    public var portionGrams: Double?
    /// Preselected when a Meal starts from this Food.
    public var carbAbsorption: CarbAbsorption?
    /// Where the figures come from: the label, a database, an estimate.
    public var source: String?
    public var notes: String
    public let createdAt: Date
    /// The Food Adjustment the user approved; nil until they do.
    public var adjustment: FoodAdjustment?

    public init(
        id: UUID = UUID(),
        name: String,
        aliases: [String] = [],
        basis: FoodBasis = .portion,
        nutrients: Nutrients = Nutrients(),
        portionName: String? = nil,
        portionGrams: Double? = nil,
        carbAbsorption: CarbAbsorption? = nil,
        source: String? = nil,
        notes: String = "",
        createdAt: Date = Date(),
        adjustment: FoodAdjustment? = nil
    ) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.basis = basis
        self.nutrients = nutrients
        self.portionName = portionName
        self.portionGrams = portionGrams
        self.carbAbsorption = carbAbsorption
        self.source = source
        self.notes = notes
        self.createdAt = createdAt
        self.adjustment = adjustment
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            aliases: try container.decodeIfPresent([String].self, forKey: .aliases) ?? [],
            basis: try container.decodeIfPresent(FoodBasis.self, forKey: .basis) ?? .portion,
            nutrients: try container.decodeIfPresent(Nutrients.self, forKey: .nutrients) ?? Nutrients(),
            portionName: try container.decodeIfPresent(String.self, forKey: .portionName),
            portionGrams: try container.decodeIfPresent(Double.self, forKey: .portionGrams),
            carbAbsorption: try? container.decodeIfPresent(CarbAbsorption.self, forKey: .carbAbsorption),
            source: try container.decodeIfPresent(String.self, forKey: .source),
            notes: try container.decodeIfPresent(String.self, forKey: .notes) ?? "",
            createdAt: try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast,
            adjustment: try? container.decodeIfPresent(FoodAdjustment.self, forKey: .adjustment)
        )
    }

    /// The figures for `amount`; everything is unknown when the amount cannot be converted for lack of a portion weight.
    public func nutrients(for amount: FoodAmount) -> Nutrients {
        let factor: Double? = switch (basis, amount.unit) {
        case (.portion, .portion): amount.value
        case (.portion, .gram): portionGrams.flatMap { $0 > 0 ? amount.value / $0 : nil }
        case (.per100g, .gram): amount.value / 100
        case (.per100g, .portion): portionGrams.map { $0 * amount.value / 100 }
        }
        return factor.map(nutrients.scaled) ?? Nutrients()
    }

    /// One portion, or 100 g of a Food with no portion weight.
    public var usualAmount: FoodAmount {
        basis == .per100g && portionGrams == nil ? FoodAmount(100, .gram) : FoodAmount(1, .portion)
    }

    /// The same amount in another unit, or one portion or 100 g when the portion's weight is unknown.
    public func amount(_ amount: FoodAmount, in unit: FoodUnit) -> FoodAmount {
        guard amount.unit != unit else { return amount }
        guard let portionGrams, portionGrams > 0 else { return unit == .portion ? FoodAmount(1, .portion) : FoodAmount(100, .gram) }
        let value = unit == .gram ? amount.value * portionGrams : amount.value / portionGrams
        return FoodAmount((value * 100).rounded() / 100, unit)
    }

    public func logged(_ amount: FoodAmount) -> MealFood {
        MealFood(foodId: id, name: name, amount: amount, nutrients: nutrients(for: amount))
    }

    public static let maximumNameLength = 100
    public static let maximumNotesLength = 1000
    public static let maximumAliases = 20

    /// Nil when the Food can be saved, otherwise a message naming the first problem.
    public var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "A food needs a name." }
        if name.count > Self.maximumNameLength || aliases.contains(where: { $0.count > Self.maximumNameLength }) {
            return "Names can be at most \(Self.maximumNameLength) characters."
        }
        if aliases.count > Self.maximumAliases { return "A food can have at most \(Self.maximumAliases) other names." }
        if notes.count > Self.maximumNotesLength { return "Notes can be at most \(Self.maximumNotesLength) characters." }
        if (source?.count ?? 0) > Self.maximumNameLength || (portionName?.count ?? 0) > Self.maximumNameLength {
            return "The source and the portion can be at most \(Self.maximumNameLength) characters."
        }
        if let portionGrams, !(1...5000).contains(portionGrams) { return "A portion must weigh between 1 and 5000 g." }
        let limit = basis == .per100g ? 100.0 : 1000.0
        for field in Nutrients.fields {
            guard let value = nutrients[keyPath: field.path] else { continue }
            let maximum = field.name == "energy" ? limit * 10 : limit
            if !(0...maximum).contains(value) { return "\(field.name.capitalized) must be between 0 and \(Int(maximum)) \(field.name == "energy" ? "kcal" : "g")." }
        }
        return nil
    }

    public var isValid: Bool { validationError == nil }

    /// "per portion (1 bowl, 250 g)" or "per 100 g".
    public var basisLabel: String {
        let portion = [portionName, portionGrams.map { "\(formatTherapyNumber($0)) g" }].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
        switch basis {
        case .portion: return "per portion" + (portion.isEmpty ? "" : " (\(portion))")
        case .per100g: return "per 100 g" + (portion.isEmpty ? "" : ", portion \(portion)")
        }
    }
}

/// A Food as it was logged on a Meal. Its figures are a copy, so editing the Food never rewrites the Meal.
public struct MealFood: Codable, Equatable, Sendable {
    public var foodId: UUID
    public var name: String
    public var amount: FoodAmount
    public var nutrients: Nutrients

    public init(foodId: UUID, name: String, amount: FoodAmount, nutrients: Nutrients) {
        self.foodId = foodId
        self.name = name
        self.amount = amount
        self.nutrients = nutrients
    }
}

private func searchKey(_ text: String) -> String {
    // Folding leaves ø and æ alone: they are letters, not accents.
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .replacingOccurrences(of: "ø", with: "o")
        .replacingOccurrences(of: "æ", with: "ae")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Foods whose name, another name or notes hold every word of `query`, best matches first; all of them by name for an empty query.
public func searchFoods(_ foods: [Food], query: String) -> [Food] {
    let key = searchKey(query)
    let words = key.split(whereSeparator: \.isWhitespace)
    return foods.compactMap { food -> (Food, Int)? in
        let names = ([food.name] + food.aliases).map(searchKey)
        guard !words.isEmpty else { return (food, 0) }
        if names.contains(key) { return (food, 0) }
        if names.contains(where: { $0.hasPrefix(key) }) { return (food, 1) }
        let all = names.joined(separator: " ")
        if words.allSatisfy({ all.contains($0) }) { return (food, 2) }
        let withNotes = all + " " + searchKey(food.notes)
        return words.allSatisfy { withNotes.contains($0) } ? (food, 3) : nil
    }
    .sorted { ($0.1, searchKey($0.0.name), $0.0.id.uuidString) < ($1.1, searchKey($1.0.name), $1.0.id.uuidString) }
    .map(\.0)
}

/// The Food that already goes by `name`, so the same one is not saved twice.
public func existingFood(named name: String, in foods: [Food], except id: UUID? = nil) -> Food? {
    let key = searchKey(name)
    return foods.first { $0.id != id && ([$0.name] + $0.aliases).map(searchKey).contains(key) }
}

public extension Meal {
    /// A Food must bring at least this share of a Meal's carbs for the Meal's glucose to say something about it.
    static let mainFoodShare = 0.7

    /// The one Food this Meal's glucose response belongs to; nil for a Meal of several Foods with none dominant.
    var mainFood: MealFood? {
        guard let foods, !foods.isEmpty, carbsGrams > 0 else { return nil }
        if foods.count == 1, foods[0].nutrients.carbsGrams == nil { return foods[0] }
        return foods.first { ($0.nutrients.carbsGrams ?? 0) >= Self.mainFoodShare * carbsGrams }
    }

    /// The carbs logged agree with what `food` says now, so what was learned with one holds for the other.
    func matchesFigures(of food: Food) -> Bool {
        guard let logged = mainFood, logged.foodId == food.id else { return false }
        func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= max(0.1 * b, 1) }
        if let expected = food.nutrients(for: logged.amount).carbsGrams {
            guard let carbs = logged.nutrients.carbsGrams, close(carbs, expected) else { return false }
        }
        if let foods, let total = Nutrients.total(foods.map(\.nutrients)).carbsGrams { return close(carbsGrams, total) }
        return true
    }
}
