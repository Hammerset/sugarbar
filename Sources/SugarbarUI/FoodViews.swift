import SwiftUI
import SugarbarCore

/// The Foods remembered, what was learned about each, and the notes. Pushed on the phone, a Settings tab on the Mac.
public struct FoodsView: View {
    let model: GlucoseModel
    @State private var query = ""
    @State private var isAdding = false

    public init(model: GlucoseModel) { self.model = model }

    public var body: some View {
        List {
            Section {
                TextField("Search foods", text: $query)
                let found = searchFoods(model.foods, query: query)
                ForEach(found) { food in
                    NavigationLink {
                        FoodDetailView(model: model, foodId: food.id)
                    } label: {
                        FoodRow(food: food, learning: model.foodLearning[food.id])
                    }
                }
                if found.isEmpty {
                    Text(model.foods.isEmpty ? "Foods you save show here, ready for the next Meal." : "No food matches.")
                        .foregroundStyle(.secondary)
                }
                Button("New Food…", systemImage: "plus") { isAdding = true }
            } header: {
                Text("Foods")
            }
        }
        .navigationTitle("Foods")
        .sheet(isPresented: $isAdding) { FoodEditor(model: model, food: Food(name: "")) }
        .task { model.learnFromFoods() }
    }
}

struct FoodRow: View {
    let food: Food
    let learning: FoodLearning?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(food.name)
            Text(food.nutrients.line.map { "\($0), \(food.basisLabel)" } ?? "No figures yet")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let learning, !learning.occasions.isEmpty {
                Text(learning.summary.line)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct FoodDetailView: View {
    let model: GlucoseModel
    let foodId: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var isEditing = false
    @State private var confirmsDelete = false

    var body: some View {
        if let food = model.foods.first(where: { $0.id == foodId }) {
            content(food, learning: model.foodLearning[foodId])
        } else {
            Text("This food was deleted.").foregroundStyle(.secondary)
        }
    }

    private func content(_ food: Food, learning: FoodLearning?) -> some View {
        List {
            Section {
                figure("Carbs", food.nutrients.carbsGrams, "g")
                figure("Fat", food.nutrients.fatGrams, "g")
                figure("Protein", food.nutrients.proteinGrams, "g")
                figure("Fibre", food.nutrients.fibreGrams, "g")
                figure("Energy", food.nutrients.energyKcal, "kcal")
                if let speed = food.carbAbsorption { LabeledContent("Absorption", value: speed.label) }
                if let source = food.source, !source.isEmpty { LabeledContent("Figures from", value: source) }
                if !food.aliases.isEmpty { LabeledContent("Also called", value: food.aliases.joined(separator: ", ")) }
                if !food.notes.isEmpty { Text(food.notes) }
                Button("Edit…") { isEditing = true }
            } header: {
                Text(food.basisLabel.prefix(1).uppercased() + food.basisLabel.dropFirst())
            }
            responseSection(learning)
            occasionsSection(learning)
            Section {
                Button("Delete Food", role: .destructive) { confirmsDelete = true }
            }
        }
        .navigationTitle(food.name)
        .sheet(isPresented: $isEditing) { FoodEditor(model: model, food: food) }
        .confirmationDialog("Delete \(food.name)?", isPresented: $confirmsDelete) {
            Button("Delete", role: .destructive) {
                model.deleteFood(food)
                dismiss()
            }
        } message: {
            Text("Meals logged with it keep their figures.")
        }
    }

    private func responseSection(_ learning: FoodLearning?) -> some View {
        Section {
            if let learning {
                Text(learning.summary.line)
            } else {
                Text("Looking through your History…").foregroundStyle(.secondary)
            }
        } header: {
            Text("How Glucose Responds")
        } footer: {
            Text("For you and Claude to weigh. The Forecast and the Suggested Dose do not use it.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func occasionsSection(_ learning: FoodLearning?) -> some View {
        if let learning, !learning.occasions.isEmpty {
            Section("Last 180 Days") {
                ForEach(learning.occasions.prefix(30)) { FoodOccasionRow(occasion: $0) }
            }
        }
    }

    private func figure(_ label: String, _ value: Double?, _ unit: String) -> some View {
        LabeledContent(label) {
            Text(value.map { "\(formatTherapyNumber($0)) \(unit)" } ?? "Unknown")
                .foregroundStyle(value == nil ? .tertiary : .secondary)
        }
    }
}

struct FoodOccasionRow: View {
    let occasion: FoodOccasion

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(occasion.meal.timestamp.formatted(.dateTime.day().month(.abbreviated).hour().minute())) · \(occasion.food.amount.label) · \(formatGrams(occasion.meal.carbsGrams)) g · \(formatUnits(occasion.bolusUnits)) u")
            if let baseline = occasion.baseline, let peak = occasion.peak, let time = occasion.timeToPeak {
                Text("\(formatMmolPerL(baseline)) → \(formatMmolPerL(peak)) after \(Int(time / 60)) min" + laterValues)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let low = occasion.firstLow {
                Text("Low at \(low.formatted(date: .omitted, time: .shortened))").font(.footnote).foregroundStyle(.red)
            }
            if !occasion.isClean {
                Text("Not counted: " + occasion.issues.map(\.label).joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(occasion.remarks.filter { !$0.isEmpty }, id: \.self) { Text($0).font(.footnote).italic() }
        }
    }

    private var laterValues: String {
        occasion.glucoseAtHour.keys.sorted().map { " · \($0) h \(formatMmolPerL(occasion.glucoseAtHour[$0]!))" }.joined()
    }
}

/// Adds or changes a Food. A figure left empty stays unknown.
struct FoodEditor: View {
    let model: GlucoseModel
    @State var food: Food
    var onSave: (Food) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var aliases = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $food.name)
                    TextField("Other names, separated by commas", text: $aliases)
                }
                Section {
                    Picker("Figures are", selection: $food.basis) {
                        ForEach(FoodBasis.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    figure("Carbs", $food.nutrients.carbsGrams, "g")
                    figure("Fat", $food.nutrients.fatGrams, "g")
                    figure("Protein", $food.nutrients.proteinGrams, "g")
                    figure("Fibre", $food.nutrients.fibreGrams, "g")
                    figure("Energy", $food.nutrients.energyKcal, "kcal")
                    TextField("Where the figures come from", text: optional($food.source))
                } header: {
                    Text("Nutrition")
                } footer: {
                    Text(food.basis == .per100g
                        ? "As on the label, carbs without fibre. Weigh the food the way the label means it, dry or cooked, and say which in the name. Leave empty what you don't know."
                        : "For when you don't know the weight, such as a restaurant dish. Leave empty what you don't know.").foregroundStyle(.secondary)
                }
                Section("Usual Portion") {
                    TextField("What it is, e.g. 1 bowl", text: optional($food.portionName))
                    figure("Weight", $food.portionGrams, "g")
                    Picker("Absorption", selection: $food.carbAbsorption) {
                        Text("Not set").tag(CarbAbsorption?.none)
                        ForEach(CarbAbsorption.allCases, id: \.self) { Text($0.label).tag(CarbAbsorption?.some($0)) }
                    }
                }
                Section("Notes") {
                    TextField("Anything worth remembering", text: $food.notes, axis: .vertical)
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle(food.name.isEmpty ? "New Food" : food.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
        }
        .personalSheetSize()
        .onAppear { aliases = food.aliases.joined(separator: ", ") }
    }

    private func save() {
        var saved = food
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.aliases = aliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        problem = saved.validationError
        for name in [saved.name] + saved.aliases where problem == nil {
            if let same = existingFood(named: name, in: model.foods, except: saved.id) { problem = "\(name) is already saved as \(same.name)." }
        }
        guard problem == nil else { return }
        model.saveFood(saved)
        onSave(saved)
        dismiss()
    }

    private func figure(_ label: String, _ value: Binding<Double?>, _ unit: String) -> some View {
        LabeledContent(label) {
            HStack {
                TextField("Unknown", value: value, format: .number.precision(.fractionLength(0...1)))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90)
                    .decimalKeyboard()
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }

    private func optional(_ text: Binding<String?>) -> Binding<String> {
        Binding(get: { text.wrappedValue ?? "" }, set: { text.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}

/// The remembered Foods a Meal is made of, with how glucose went after each before.
public struct MealFoodsSection: View {
    @Binding var draft: MealDraft
    let model: GlucoseModel
    @State private var isPicking = false
    @State private var newFood: Food?

    public init(draft: Binding<MealDraft>, model: GlucoseModel) {
        _draft = draft
        self.model = model
    }

    public var body: some View {
        Section {
            ForEach(Array((draft.foods ?? []).enumerated()), id: \.offset) { index, logged in
                row(logged, index: index)
            }
            Button("Add a Saved Food…", systemImage: "fork.knife") { isPicking = true }
                // On the one row that is always there: on the Section they would go on every row, and compete.
                .sheet(isPresented: $isPicking) {
                    FoodPicker(model: model) { draft.add($0) }
                }
                .sheet(item: $newFood) { food in
                    FoodEditor(model: model, food: food) { draft.attach($0) }
                }
            if draft.foods?.isEmpty != false, draft.carbsGrams > 0 {
                Button("Remember This as a Food…", systemImage: "plus") { newFood = draft.asFood() }
            }
        } header: {
            Text("Foods")
        } footer: {
            if draft.hasUnknownFoodCarbs {
                Text("The carbs of a food here are unknown, so enter the Meal's carbs yourself.").foregroundStyle(.orange)
            }
        }
    }

    private func row(_ logged: MealFood, index: Int) -> some View {
        let food = model.foods.first { $0.id == logged.foodId }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(logged.name)
                Spacer()
                TextField("Amount", value: Binding(
                    get: { logged.amount.value },
                    set: { if let food { draft.setAmount(FoodAmount($0, logged.amount.unit), of: food, at: index) } }
                ), format: .number.precision(.fractionLength(0...2)))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .decimalKeyboard()
                    .disabled(food == nil)
                Picker("Unit", selection: Binding(
                    get: { logged.amount.unit },
                    set: { if let food { draft.setAmount(food.amount(logged.amount, in: $0), of: food, at: index) } }
                )) {
                    Text(food?.portionName ?? "portions").tag(FoodUnit.portion)
                    Text("g").tag(FoodUnit.gram)
                }
                .labelsHidden()
                .fixedSize()
                .disabled(food == nil)
                Button("Remove", systemImage: "minus.circle") { draft.removeFood(at: index) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            Text(logged.nutrients.line ?? "No figures known for this amount")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

struct FoodPicker: View {
    let model: GlucoseModel
    let onPick: (Food) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var isAdding = false

    var body: some View {
        NavigationStack {
            List {
                TextField("Search foods", text: $query)
                ForEach(searchFoods(model.foods, query: query)) { food in
                    Button { pick(food) } label: {
                        FoodRow(food: food, learning: model.foodLearning[food.id])
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                Button("New Food…", systemImage: "plus") { isAdding = true }
            }
            .navigationTitle("Saved Foods")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .sheet(isPresented: $isAdding) {
                FoodEditor(model: model, food: Food(name: query)) { pick($0) }
            }
        }
        .personalSheetSize()
    }

    private func pick(_ food: Food) {
        onPick(food)
        dismiss()
    }
}

/// Beside the Suggested Dose: what is remembered about the Foods in the Meal, and that the dose leaves it out.
struct FoodDoseNotes: View {
    let notes: [FoodDoseNote]

    var body: some View {
        ForEach(notes) { note in
            Label {
                Text("\(note.name): \(note.response)")
            } icon: {
                Image(systemName: "fork.knife")
            }
            .font(.footnote)
        }
        if !notes.isEmpty {
            Text("For you to weigh: the Suggested Dose above does not count it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

public struct FoodDoseNote: Identifiable, Equatable {
    public let id: UUID
    let name: String
    let response: String
}

public extension GlucoseModel {
    /// What to show beside the Suggested Dose for the Foods in `draft`: only those eaten before.
    func foodDoseNotes(for draft: MealDraft) -> [FoodDoseNote] {
        var seen: Set<UUID> = []
        return (draft.foods ?? []).filter { seen.insert($0.foodId).inserted }.compactMap { logged in
            guard let learning = foodLearning[logged.foodId], !learning.occasions.isEmpty else { return nil }
            return FoodDoseNote(id: logged.foodId, name: logged.name, response: learning.summary.line)
        }
    }
}

extension View {
    /// Sheets on the Mac take their content's size, and a Form has none.
    @ViewBuilder
    func personalSheetSize() -> some View {
        #if os(macOS)
        frame(width: 460, height: 560)
        #else
        self
        #endif
    }
}
