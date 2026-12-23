import SwiftUI
import SugarbarCore

public enum MealEntryMode: Hashable {
    case plan
    case log
}

/// A Meal being planned, logged or edited: the user's figures and, while planning, the dose they settled on.
public struct MealDraft: Equatable {
    public var carbsGrams: Double
    public var summary: String
    public var timestamp: Date
    public var estimatedCarbsGrams: Double?
    public var fatGrams: Double?
    public var proteinGrams: Double?
    public var energyKcal: Double?
    public var fibreGrams: Double?
    /// Nil when the Meal never had any; see `Meal.foods`.
    public private(set) var foods: [MealFood]?
    public var absorption: AbsorptionSpeed?
    public var carbAbsorption: CarbAbsorption
    public var plannedUnits: Double
    public var splitsDose: Bool
    public var nowUnits: Double
    public var takenUnits: Double
    public var suggestedUnits: Double?
    public private(set) var hasEditedUnits: Bool
    public private(set) var editing: Meal?

    public init() {
        carbsGrams = 0
        summary = ""
        timestamp = Date()
        estimatedCarbsGrams = nil
        fatGrams = nil
        proteinGrams = nil
        energyKcal = nil
        fibreGrams = nil
        foods = nil
        absorption = nil
        carbAbsorption = .normal
        plannedUnits = 0
        splitsDose = false
        nowUnits = 0
        takenUnits = 0
        suggestedUnits = nil
        hasEditedUnits = false
        editing = nil
    }

    public init(editing meal: Meal) {
        self.init()
        carbsGrams = meal.carbsGrams
        summary = meal.summary
        timestamp = meal.timestamp
        estimatedCarbsGrams = meal.estimatedCarbsGrams
        fatGrams = meal.fatGrams
        proteinGrams = meal.proteinGrams
        energyKcal = meal.energyKcal
        fibreGrams = meal.fibreGrams
        foods = meal.foods
        absorption = meal.absorption
        carbAbsorption = meal.carbAbsorption
        if let plan = meal.plan {
            plannedUnits = plan.units
            takenUnits = plan.takenUnits
            suggestedUnits = plan.suggestedUnits
            splitsDose = plan.firstUnits != nil
            nowUnits = plan.firstUnits ?? plan.units
            hasEditedUnits = true
        }
        editing = meal
    }

    /// After a save mid-plan (logging part of the dose), so later saves update the same Meal.
    public mutating func markSaved(_ meal: Meal) {
        editing = meal
    }

    public mutating func add(_ food: Food) {
        changeFoods { $0.append(food.logged(food.usualAmount)) }
        if foods?.count == 1, let speed = food.carbAbsorption { carbAbsorption = speed }
    }

    public mutating func setAmount(_ amount: FoodAmount, of food: Food, at index: Int) {
        guard amount.value > 0, foods?.indices.contains(index) == true else { return }
        changeFoods { $0[index] = food.logged(amount) }
    }

    public mutating func removeFood(at index: Int) {
        guard foods?.indices.contains(index) == true else { return }
        changeFoods { $0.remove(at: index) }
    }

    /// The figures follow the Foods; one that a Food lacks is left for the user, never counted as zero.
    private mutating func changeFoods(_ change: (inout [MealFood]) -> Void) {
        var changed = foods ?? []
        let oldNames = changed.map(\.name).joined(separator: ", ")
        change(&changed)
        foods = changed
        guard !changed.isEmpty else { return }
        let total = Nutrients.total(changed.map(\.nutrients))
        if let carbs = total.carbsGrams { carbsGrams = carbs }
        (fatGrams, proteinGrams, fibreGrams, energyKcal) = (total.fatGrams, total.proteinGrams, total.fibreGrams, total.energyKcal)
        if summary.isEmpty || summary == oldNames { summary = changed.map(\.name).joined(separator: ", ") }
    }

    /// The Meal as typed, as one portion of a new Food.
    /// Per portion, as the Meal's weight is not known.
    public func asFood() -> Food {
        Food(
            name: summary == "Meal" ? "" : summary.trimmingCharacters(in: .whitespacesAndNewlines),
            basis: .portion,
            nutrients: Nutrients(carbsGrams: carbsGrams > 0 ? carbsGrams : nil, fatGrams: fatGrams, proteinGrams: proteinGrams, fibreGrams: fibreGrams, energyKcal: energyKcal),
            carbAbsorption: carbAbsorption == .normal ? nil : carbAbsorption
        )
    }

    /// Links the Meal to the Food just saved from it, keeping the Meal's own figures.
    public mutating func attach(_ food: Food) {
        foods = [food.logged(food.usualAmount)]
        if summary.isEmpty { summary = food.name }
    }

    public var hasUnknownFoodCarbs: Bool { foods?.contains { $0.nutrients.carbsGrams == nil } == true }

    public var isValid: Bool { carbsGrams > 0 && carbsGrams <= maxMealCarbsGrams }

    public var isEditingPlan: Bool { editing?.isPlanned == true }

    /// Follows the app's calculation until the user types their own amount.
    public mutating func adoptSuggestion(_ units: Double?) {
        suggestedUnits = units
        guard !hasEditedUnits else { return }
        plannedUnits = units ?? 0
        if !splitsDose { nowUnits = plannedUnits }
    }

    public mutating func setPlannedUnits(_ units: Double) {
        plannedUnits = max(0, units)
        hasEditedUnits = true
        if !splitsDose { nowUnits = plannedUnits }
    }

/// What "Log dose" prefills: the rest of the plan once some is logged, the first part of a split, or the whole dose.
    public var unitsToLogNow: Double {
        if takenUnits > 0 { return max(0, plannedUnits - takenUnits) }
        return splitsDose ? min(nowUnits, plannedUnits) : plannedUnits
    }

    public var remainingUnits: Double { max(0, plannedUnits - takenUnits) }

    private var laterNote: String? {
        guard splitsDose else { return nil }
        let later = takenUnits > 0 ? remainingUnits : max(0, plannedUnits - nowUnits)
        guard later > 0 else { return nil }
        return "\(formatUnits(later)) u later"
    }

    public func meal(state: MealState) -> Meal? {
        guard isValid else { return nil }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let plan: MealPlan? = plannedUnits > 0 || takenUnits > 0
            ? MealPlan(
                carbsGrams: editing?.plan?.carbsGrams ?? carbsGrams,
                units: plannedUnits,
                takenUnits: takenUnits,
                suggestedUnits: suggestedUnits,
                firstUnits: splitsDose ? min(nowUnits, plannedUnits) : nil,
                strategy: editing?.plan?.strategy,
                laterNote: laterNote
            )
            : editing?.plan
        return Meal(
            id: editing?.id ?? UUID(),
            timestamp: timestamp,
            carbsGrams: carbsGrams,
            summary: trimmed.isEmpty ? "Meal" : trimmed,
            estimatedCarbsGrams: estimatedCarbsGrams,
            fatGrams: fatGrams,
            proteinGrams: proteinGrams,
            energyKcal: energyKcal,
            absorption: absorption,
            carbAbsorption: carbAbsorption,
            state: state,
            plan: plan,
            fibreGrams: fibreGrams,
            foods: foods
        )
    }
}

public let maxMealCarbsGrams: Double = 500

/// The review rows shared by the Mac window and the iOS sheet.
public struct MealReviewFields: View {
    @Binding var draft: MealDraft
    let mode: MealEntryMode

    public init(draft: Binding<MealDraft>, mode: MealEntryMode = .log) {
        _draft = draft
        self.mode = mode
    }

    public var body: some View {
        LabeledContent("Carbs") {
            HStack {
                TextField("0", value: $draft.carbsGrams, format: .number.precision(.fractionLength(0...1)))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 70)
                    .decimalKeyboard()
                Text("g").foregroundStyle(.secondary)
            }
            .font(.title3.weight(.semibold))
        }
        gramsRow("Fat", value: $draft.fatGrams)
        gramsRow("Protein", value: $draft.proteinGrams)
        if draft.fibreGrams != nil || draft.foods != nil { gramsRow("Fibre", value: $draft.fibreGrams) }
        TextField("Description", text: $draft.summary)
        Picker("Absorption", selection: $draft.carbAbsorption) {
            ForEach(CarbAbsorption.allCases, id: \.self) { speed in
                Text(speed.label).tag(speed)
            }
        }
        .pickerStyle(.segmented)
        .help(Self.absorptionHelp)
        if draft.carbAbsorption != .normal {
            Text(Self.absorptionHelp)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        DatePicker(
            mode == .plan ? "Eating at" : "Time",
            selection: $draft.timestamp,
            in: ...Date().addingTimeInterval(mode == .plan ? 12 * 3600 : 0),
            displayedComponents: [.date, .hourAndMinute]
        )
    }

    static let absorptionHelp = "Slow for pasta, pizza, creamy or fatty dishes (1.5× your carb absorption time); fast for juice, sweets or white bread (half of it)."

    private func gramsRow(_ label: String, value: Binding<Double?>) -> some View {
        LabeledContent(label) {
            HStack {
                TextField("Optional", value: value, format: .number.precision(.fractionLength(0)))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 70)
                    .decimalKeyboard()
                Text("g").foregroundStyle(.secondary)
            }
        }
    }
}

public func mealSummaryLine(_ meal: Meal) -> String {
    var line = "\(meal.timestamp.formatted(.dateTime.day().month(.abbreviated).hour().minute())) · \(formatGrams(meal.carbsGrams)) g · \(meal.summary)"
    if meal.isPlanned { line = "Planned · " + line }
    if let plan = meal.plan, plan.remainingUnits > 0, plan.takenUnits > 0 {
        line += " · \(formatUnits(plan.remainingUnits)) u still to take" + (plan.laterNote.map { " (\($0))" } ?? "")
    }
    return line
}

/// Plans not eaten yet and Meals with part of a split dose still to take, from the last 6 hours on.
public func activeMealPlans(_ meals: [Meal], now: Date = Date()) -> [Meal] {
    let since = now.addingTimeInterval(-mealPlanLifetime)
    return recentMeals(meals, now: now).filter { meal in
        guard meal.timestamp >= since else { return false }
        if meal.isPlanned { return true }
        guard let plan = meal.plan else { return false }
        return plan.takenUnits > 0 && plan.remainingUnits > 0
    }
}

/// The Meals editable from the log screens: Meal Plans and the last two weeks of eaten Meals, newest first.
public func recentMeals(_ meals: [Meal], now: Date = Date()) -> [Meal] {
    meals.filter { $0.timestamp >= now.addingTimeInterval(-HistoryWindow.twoWeeks.duration) }
        .sorted { ($0.isPlanned ? 1 : 0, $0.timestamp) > ($1.isPlanned ? 1 : 0, $1.timestamp) }
}
