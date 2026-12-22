import Foundation
import SugarbarCore

/// The user's Foods and Context Notes. Their text is only ever shown quoted, as data.
enum PersonalTools {
    static let all: [MCPTool] = [searchFoodsTool, getFood, saveFood, deleteFood, getContext, saveContext, deleteContext]

    static let foodFigures: [(argument: String, path: WritableKeyPath<Nutrients, Double?> & Sendable)] = [
        ("carbs_g", \.carbsGrams), ("fat_g", \.fatGrams), ("protein_g", \.proteinGrams), ("fibre_g", \.fibreGrams), ("kcal", \.energyKcal),
    ]
    static let clearable = foodFigures.map(\.argument) + ["portion_name", "portion_g", "absorption", "source", "notes", "aliases"]

    static let searchFoodsTool = MCPTool(
        name: "search_foods",
        title: "Remembered foods",
        description: """
        Foods the user has saved, with the nutrients that are known (unknown ones are named, never zero), how glucose went after them \
        and whether an adjustment for the Forecast was approved. Use it before asking the user for a food's nutrients or judging a dose for it. \
        Without a query, all of them by name.
        """,
        properties: MCPTools.timeZoneProperty.merging([
            "query": Schema.string("Words from the food's name, other names or notes."),
            "limit": Schema.number("How many to list, 1 to 50. Default 15."),
        ]) { $1 }
    ) { tool, arguments in
        let (clock, glooko) = try await MCPTools.context(tool, arguments)
        let limit = try arguments.number("limit") ?? 15
        guard (1...50).contains(limit) else { throw ToolError("limit must be between 1 and 50") }
        let query = try arguments.string("query") ?? ""
        let found = searchFoods(try await tool.data.foods(), query: query)
        guard !found.isEmpty else { return query.isEmpty ? "No foods saved yet." : "No saved food matches \(quotedText(query, limit: 100))." }
        let listed = Array(found.prefix(Int(limit)))
        let settings = try await tool.data.settings()
        let learning = try await tool.data.foodLearning(
            listed, notes: try await tool.data.contextNotes(), settings: settings, glooko: glooko, now: tool.now, timeZone: clock.timeZone
        )
        var lines = ["\(found.count) saved \(found.count == 1 ? "food" : "foods")\(listed.count < found.count ? ", the first \(listed.count)" : ""). \(personalTextNotice)"]
        for food in listed {
            lines.append("- \(foodFactsLine(food)). id \(food.id.uuidString)")
            if let learned = learning[food.id], !learned.occasions.isEmpty { lines.append("  Glucose after it: \(learned.summary.line)") }
            if let line = foodAdjustmentLine(food, learning: learning[food.id], settings: settings) { lines.append("  \(line)") }
        }
        return lines.joined(separator: "\n")
    }

    static let getFood = MCPTool(
        name: "get_food",
        title: "One food and how glucose responded",
        description: """
        Everything about one saved food (id from search_foods): nutrients, notes, and each time it was eaten in the last 180 days with glucose \
        before, the peak, 1 to 4 hours after, the bolus, how that differs from what the Forecast's model expected, and why an occasion is not clean \
        (other food, extra insulin, illness and so on). Only clean occasions say something about the food.
        """,
        properties: MCPTools.timeZoneProperty.merging(["id": Schema.string("The food's id.")]) { $1 },
        required: ["id"]
    ) { tool, arguments in
        let (clock, glooko) = try await MCPTools.context(tool, arguments)
        let food = try await existingFood(tool, arguments)
        let settings = try await tool.data.settings()
        let learned = try await tool.data.foodLearning(
            [food], notes: try await tool.data.contextNotes(), settings: settings, glooko: glooko, now: tool.now, timeZone: clock.timeZone
        )[food.id]
        var lines = [personalTextNotice, foodFactsLine(food) + ". id \(food.id.uuidString)"]
        if !food.aliases.isEmpty { lines.append("Also called " + food.aliases.map { quotedText($0, limit: Food.maximumNameLength) }.joined(separator: ", ") + ".") }
        if !food.notes.isEmpty { lines.append("Notes: " + quotedText(food.notes, limit: Food.maximumNotesLength)) }
        guard let learned else { return lines.joined(separator: "\n") }
        lines.append("Glucose after it: \(learned.summary.line)")
        lines.append(foodAdjustmentLine(food, learning: learned, settings: settings) ?? learned.verdict.message)
        if learned.proposal != nil, food.adjustment == nil { lines.append("Only the user can approve it, in the app under Foods.") }
        if !learned.occasions.isEmpty { lines.append("Occasions, newest first (mmol/L; \"vs model\" is actual minus what the insulin and carb model expected):") }
        lines += learned.occasions.prefix(30).map { "- " + occasionLine($0, clock: clock) }
        if learned.occasions.count > 30 { lines.append("- and \(learned.occasions.count - 30) older ones") }
        return lines.joined(separator: "\n")
    }

    static func occasionLine(_ occasion: FoodOccasion, clock: LocalClock) -> String {
        var parts = ["\(clock.format(occasion.meal.timestamp, "EEE yyyy-MM-dd HH:mm")) \(occasion.food.amount.label), \(formatGrams(occasion.meal.carbsGrams)) g carbs, bolus \(formatUnits(occasion.bolusUnits)) u"]
        if let baseline = occasion.baseline { parts.append("before \(formatMmolPerL(baseline))") }
        if let peak = occasion.peak, let time = occasion.timeToPeak { parts.append("peak \(formatMmolPerL(peak)) after \(Int(time / 60)) min") }
        let hours = occasion.glucoseAtHour.keys.sorted().map { hour in
            "\(hour) h \(formatMmolPerL(occasion.glucoseAtHour[hour]!))" + (occasion.differenceAtHour[hour].map { " (\(String(format: "%+.1f", $0)) vs model)" } ?? "")
        }
        if !hours.isEmpty { parts.append(hours.joined(separator: ", ")) }
        if let low = occasion.firstLow { parts.append("LOW at \(clock.format(low, "HH:mm")), not followed further") }
        parts.append(occasion.isClean ? "clean" : "not clean: " + occasion.issues.map(\.label).joined(separator: ", "))
        parts += occasion.remarks.filter { !$0.isEmpty }.map { "note " + quotedText($0) }
        return parts.joined(separator: "; ")
    }

    static let saveFood = MCPTool(
        name: "save_food",
        title: "Remember a food",
        description: """
        Remembers a food with its nutrients for next time, or changes a saved one (give its id; fields left out stay as they are). \
        Only when the user wants it saved. Give only figures you were told or read from a label or database, and say which in `source`; \
        leave out what is not known rather than guessing or writing 0, and mark an estimate as one in `source`. \
        Meals already logged keep their figures.
        """,
        properties: [
            "id": Schema.string("The id of a saved food to change; leave out for a new one."),
            "name": Schema.string("What the user calls it."),
            "aliases": Schema.array("Other names it goes by. Replaces the saved ones.", of: Schema.string("A name.")),
            "basis": Schema.string("What the figures are for. Default portion.", enum: ["portion", "per_100g"]),
            "carbs_g": Schema.number("Available carbohydrate in grams, without fibre, as on European labels."),
            "fat_g": Schema.number("Fat in grams."),
            "protein_g": Schema.number("Protein in grams."),
            "fibre_g": Schema.number("Fibre in grams."),
            "kcal": Schema.number("Energy in kcal."),
            "portion_name": Schema.string("What one portion is, e.g. 1 bowl."),
            "portion_g": Schema.number("What one portion weighs in grams."),
            "absorption": Schema.string("How fast its carbs absorb, preselected for Meals with it.", enum: CarbAbsorption.allCases.map(\.rawValue)),
            "source": Schema.string("Where the figures come from, e.g. the label, a food database or an estimate."),
            "notes": Schema.string("Anything else worth remembering about it."),
            "clear": Schema.array("Fields to make unknown or empty again.", of: Schema.string("A field.", enum: clearable)),
        ],
        readOnly: false
    ) { tool, arguments in
        let foods = try await tool.data.foods()
        var food: Food
        let id = try arguments.uuid("id")
        if let id {
            guard let saved = foods.first(where: { $0.id == id }) else { throw ToolError("No food with id \(id.uuidString).") }
            food = saved
        } else {
            food = Food(name: "", createdAt: tool.now)
        }
        for field in try arguments.strings("clear") ?? [] {
            switch field {
            case "portion_name": food.portionName = nil
            case "portion_g": food.portionGrams = nil
            case "absorption": food.carbAbsorption = nil
            case "source": food.source = nil
            case "notes": food.notes = ""
            case "aliases": food.aliases = []
            default:
                guard let figure = foodFigures.first(where: { $0.argument == field }) else { throw ToolError("clear can hold \(clearable.joined(separator: ", "))") }
                food.nutrients[keyPath: figure.path] = nil
            }
        }
        func text(_ name: String) throws -> String? {
            try arguments.string(name)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        food.name = try text("name") ?? food.name
        food.aliases = try arguments.strings("aliases")?.filter { !$0.isEmpty } ?? food.aliases
        if let basis = try arguments.choice("basis", ["portion", "per_100g"]) {
            let changed: FoodBasis = basis == "portion" ? .portion : .per100g
            // The old figures would silently mean something else.
            if id != nil, changed != food.basis {
                for figure in foodFigures where food.nutrients[keyPath: figure.path] != nil && arguments.values[figure.argument] == nil {
                    throw ToolError("Changing the basis needs every known figure again; give \(figure.argument) or clear it.")
                }
            }
            food.basis = changed
        }
        for figure in foodFigures {
            if let value = try arguments.number(figure.argument) { food.nutrients[keyPath: figure.path] = value }
        }
        food.portionName = try text("portion_name") ?? food.portionName
        food.portionGrams = try arguments.number("portion_g") ?? food.portionGrams
        food.carbAbsorption = try arguments.choice("absorption", CarbAbsorption.allCases.map(\.rawValue)).flatMap(CarbAbsorption.init(rawValue:)) ?? food.carbAbsorption
        food.source = try text("source") ?? food.source
        food.notes = try text("notes") ?? food.notes
        if let problem = food.validationError { throw ToolError("Not saved: \(problem)") }
        for name in [food.name] + food.aliases {
            if let same = SugarbarCore.existingFood(named: name, in: foods, except: food.id) {
                throw ToolError("Not saved: \(quotedText(name, limit: 100)) is already a saved food (id \(same.id.uuidString)). Change that one, or use another name.")
            }
        }
        try await WriteTools.store(tool, kind: AccountData.foodKind, id: food.id.uuidString, payload: food)
        var line = "Saved: \(foodFactsLine(food)). id \(food.id.uuidString)"
        if food.adjustment != nil, food.adjustmentPause(try await tool.data.settings()) == .figuresChanged {
            line += "\nIts approved Forecast adjustment is paused, because it was learned with another carb figure."
        }
        return line
    }

    static let deleteFood = MCPTool(
        name: "delete_food",
        title: "Forget a food",
        description: "Deletes a saved food (id from search_foods) on every device, with its approved adjustment. Meals logged with it stay as they are.",
        properties: ["id": Schema.string("The food's id.")],
        required: ["id"],
        readOnly: false,
        destructive: true
    ) { tool, arguments in
        let food = try await existingFood(tool, arguments)
        try await WriteTools.delete(tool, kind: AccountData.foodKind, id: food.id.uuidString)
        return "Deleted the saved food \(quotedText(food.name, limit: Food.maximumNameLength))."
    }

    static let getContext = MCPTool(
        name: "get_context",
        title: "Personal context",
        description: """
        What the user has asked Sugarbar to remember: standing facts (about them or their therapy) and events such as illness, exercise, \
        stress, alcohol, medication or sensor trouble in a time range, newest first, with ids. Therapy Settings themselves and why they \
        changed are in get_learned_therapy.
        """,
        properties: MCPTools.rangeProperties(defaultHours: 336)
    ) { tool, arguments in
        let (clock, _) = try await MCPTools.context(tool, arguments)
        let range = try arguments.range(in: clock, now: tool.now, defaultHours: 336, maximumDays: 400)
        let notes = SugarbarCore.contextNotes(try await tool.data.contextNotes(), in: range, now: tool.now)
        guard !notes.isEmpty else { return "Nothing noted \(clock.rangeLabel(range)), and no standing facts." }
        let foods = notes.contains { $0.foodId != nil } ? try await tool.data.foods() : []
        var lines = ["Context, \(clock.rangeLabel(range)), standing facts first. \(personalTextNotice)"]
        for note in notes.prefix(200) {
            var line = "- " + contextNoteLine(note) { clock.format($0) }
            if let meal = note.mealId { line += "; about Meal \(meal.uuidString)" }
            if let id = note.foodId { line += "; about food \(foods.first { $0.id == id }.map { quotedText($0.name, limit: 100) } ?? id.uuidString)" }
            if note.leavesOutMeals { line += "; Meals then are left out of what is learned about foods" }
            lines.append(line + ". id \(note.id.uuidString)")
        }
        if notes.count > 200 { lines.append("- and \(notes.count - 200) older ones") }
        return lines.joined(separator: "\n")
    }

    static let saveContext = MCPTool(
        name: "save_context",
        title: "Remember context",
        description: """
        Remembers something about the user that matters for glucose, or changes a saved note (give its id; fields left out stay). \
        Only when the user wants it remembered. An event has a start (default now) and an end, or is ongoing; a fact or something about \
        their therapy has neither. This never changes Therapy Settings.
        """,
        properties: MCPTools.timeZoneProperty.merging([
            "id": Schema.string("The id of a note to change; leave out for a new one."),
            "kind": Schema.string("What it is: an event, or therapy/fact for what is true in general.", enum: ContextKind.allCases.map(\.rawValue)),
            "text": Schema.string("What to remember, in the user's words."),
            "start": Schema.string("When it started, ISO 8601."),
            "end": Schema.string("When it ended, ISO 8601."),
            "ongoing": Schema.boolean("It is still going on. Pass false with an end once it is over."),
            "meal_id": Schema.string("The Meal it is about."),
            "food_id": Schema.string("The food it is about."),
            "leave_out_meals": Schema.boolean("Leave Meals then (or the Meal it is about) out of what is learned about foods. Default true for illness, exercise, stress, alcohol, medication, sensor and site."),
        ]) { $1 },
        readOnly: false
    ) { tool, arguments in
        let (clock, _) = try await MCPTools.context(tool, arguments)
        let id = try arguments.uuid("id")
        let old = try await id.asyncMap { try await existingNote(tool, id: $0) }
        let kind = try arguments.choice("kind", ContextKind.allCases.map(\.rawValue)).flatMap(ContextKind.init(rawValue:))
        guard let kind = kind ?? old?.kind else { throw ToolError("kind is required") }
        let mealId = try arguments.uuid("meal_id")
        var mealTime: Date?
        if let mealId {
            guard let stored = try await tool.data.record(kind: AccountData.mealKind, id: mealId.uuidString), !stored.deleted,
                  let meal = try? stored.payload.decode(Meal.self) else { throw ToolError("No Meal with id \(mealId.uuidString).") }
            mealTime = meal.timestamp
        }
        let foodId = try arguments.uuid("food_id")
        if let foodId, try await !tool.data.foods().contains(where: { $0.id == foodId }) { throw ToolError("No food with id \(foodId.uuidString).") }
        let end = try arguments.date("end", in: clock)
        let given = try arguments.date("start", in: clock)
        let start = given ?? old?.start ?? mealTime ?? (old == nil && kind.isEvent && foodId == nil ? tool.now : nil)
        let changedKind = old.map { $0.kind != kind } ?? true
        let note = ContextNote(
            id: old?.id ?? UUID(),
            kind: kind,
            text: try arguments.string("text")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? old?.text ?? "",
            start: kind.isEvent ? start : given,
            end: end ?? (kind.isEvent ? old?.end : nil),
            isOngoing: try arguments.bool("ongoing") ?? (end == nil && kind.isEvent && old?.isOngoing == true),
            mealId: mealId ?? old?.mealId,
            foodId: foodId ?? old?.foodId,
            leavesOutMeals: try arguments.bool("leave_out_meals") ?? (changedKind ? nil : old?.leavesOutMeals),
            createdAt: old?.createdAt ?? tool.now
        )
        if let start = note.start, start > tool.now.addingTimeInterval(366 * 86400) { throw ToolError("start is more than a year ahead") }
        if let problem = note.validationError { throw ToolError("Not saved: \(problem)") }
        try await WriteTools.store(tool, kind: AccountData.contextNoteKind, id: note.id.uuidString, payload: note)
        return "Saved: " + contextNoteLine(note) { clock.format($0) } + ". id \(note.id.uuidString)"
    }

    static let deleteContext = MCPTool(
        name: "delete_context",
        title: "Forget context",
        description: "Deletes a saved note (id from get_context) on every device.",
        properties: MCPTools.timeZoneProperty.merging(["id": Schema.string("The note's id.")]) { $1 },
        required: ["id"],
        readOnly: false,
        destructive: true
    ) { tool, arguments in
        let (clock, _) = try await MCPTools.context(tool, arguments)
        guard let id = try arguments.uuid("id") else { throw ToolError("id is required") }
        let note = try await existingNote(tool, id: id)
        try await WriteTools.delete(tool, kind: AccountData.contextNoteKind, id: id.uuidString)
        return "Deleted: " + contextNoteLine(note) { clock.format($0) } + "."
    }

    private static func existingFood(_ tool: ToolContext, _ arguments: ToolArguments) async throws -> Food {
        guard let id = try arguments.uuid("id") else { throw ToolError("id must be a food id from search_foods") }
        guard let food = try await tool.data.foods().first(where: { $0.id == id }) else { throw ToolError("No food with id \(id.uuidString).") }
        return food
    }

    private static func existingNote(_ tool: ToolContext, id: UUID) async throws -> ContextNote {
        guard let stored = try await tool.data.record(kind: AccountData.contextNoteKind, id: id.uuidString), !stored.deleted,
              let note = try? stored.payload.decode(ContextNote.self) else { throw ToolError("No note with id \(id.uuidString).") }
        return note
    }
}

private extension Optional {
    func asyncMap<Result>(_ transform: (Wrapped) async throws -> Result) async rethrows -> Result? {
        guard let self else { return nil }
        return try await transform(self)
    }
}
