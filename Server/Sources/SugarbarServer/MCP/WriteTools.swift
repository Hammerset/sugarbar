import Foundation
import PostgresNIO
import SugarbarCore

/// Writes the same sync records the apps write, so both apps pick them up on their next sync and
/// the Glooko bridge sends them on (and removes a manual Dose once its pen Dose arrives).
enum WriteTools {
    static let all: [MCPTool] = [logMeal, editMeal, deleteMeal, logDose, deleteDose, proposeTherapySettings]

    /// A retried tool call must not log the same insulin or carbs twice.
    static let duplicateWindow: TimeInterval = 10 * 60

    static let mealProperties: [String: JSONValue] = [
        "time": Schema.string("When it was (or will be) eaten, ISO 8601. Defaults to now."),
        "carbs_g": Schema.number("Carbohydrates in grams."),
        "fat_g": Schema.number("Fat in grams."),
        "protein_g": Schema.number("Protein in grams."),
        "kcal": Schema.number("Energy in kcal."),
        "fibre_g": Schema.number("Fibre in grams, not part of carbs_g."),
        "foods": Schema.array(
            "The remembered foods it was made of (ids from search_foods), so glucose after it is remembered for them. Figures not given are filled in from the foods; an empty list takes the foods off a Meal.",
            of: Schema.object([
                "food_id": Schema.string("The food's id."),
                "portions": Schema.number("How many portions. Give this or grams; one portion if neither."),
                "grams": Schema.number("How many grams."),
            ], required: ["food_id"])
        ),
        "absorption": Schema.string("How fast the carbs absorb; each speed has its own time in Therapy Settings.", enum: CarbAbsorption.allCases.map(\.rawValue)),
        "note": Schema.string("What was eaten, shown with the Meal."),
        "state": Schema.string("eaten, or planned for later.", enum: ["eaten", "planned"]),
    ]

    static let logMeal = MCPTool(
        name: "log_meal",
        title: "Log a meal",
        description: """
        Logs a Meal on every device (and in Glooko, if the bridge is on). Only for a meal the user asked to log. Needs carbs_g, or foods whose carbs are known. \
        Refuses one with the same carbs within 10 minutes of an existing Meal unless allow_duplicate is true.
        """,
        properties: MCPTools.timeZoneProperty.merging(mealProperties) { $1 }.merging([
            "allow_duplicate": Schema.boolean("Log even if a Meal with the same carbs is within 10 minutes."),
        ]) { $1 },
        required: [],
        readOnly: false
    ) { tool, arguments in
        let (clock, _) = try await MCPTools.context(tool, arguments)
        let time = try arguments.date("time", in: clock) ?? tool.now
        var fields = try MealFields(arguments)
        try await fields.addFoods(arguments, tool: tool)
        guard let carbs = fields.carbs else {
            throw ToolError(fields.foods?.isEmpty == false ? "carbs_g is required: the carbs of these foods are not all known" : "carbs_g is required")
        }
        let state = fields.state ?? .eaten
        try checkMealTime(time, state: state, now: tool.now)
        if try arguments.bool("allow_duplicate") != true {
            let nearby = try await tool.data.meals(in: time.addingTimeInterval(-duplicateWindow)...time.addingTimeInterval(duplicateWindow))
            if let same = nearby.first(where: { abs($0.carbsGrams - carbs) < 0.5 }) {
                throw ToolError("Not logged: a Meal with \(formatGrams(carbs)) g carbs is already at \(clock.format(same.timestamp, "HH:mm")) (id \(same.id.uuidString)). Pass allow_duplicate if this is another one.")
            }
        }
        let meal = Meal(
            timestamp: time,
            carbsGrams: carbs,
            summary: fields.note ?? "",
            fatGrams: fields.fat,
            proteinGrams: fields.protein,
            energyKcal: fields.kcal,
            carbAbsorption: fields.absorption ?? .normal,
            state: state,
            fibreGrams: fields.fibre,
            foods: fields.foods
        )
        try await store(tool, kind: AccountData.mealKind, id: meal.id.uuidString, payload: meal)
        return "Logged: " + MCPTools.mealLine(meal, clock: clock, glooko: nil)
    }

    static let editMeal = MCPTool(
        name: "edit_meal",
        title: "Edit a meal",
        description: "Changes the given fields of a Meal (id from get_meals); others stay as they are, but new foods replace all its figures, so carbs_g is needed when their carbs are not all known. Pass an empty note to clear it.",
        properties: MCPTools.timeZoneProperty.merging(mealProperties) { $1 }.merging([
            "id": Schema.string("The Meal's id."),
        ]) { $1 },
        required: ["id"],
        readOnly: false
    ) { tool, arguments in
        let (clock, _) = try await MCPTools.context(tool, arguments)
        let old = try await existingMeal(tool, arguments)
        var fields = try MealFields(arguments)
        try await fields.addFoods(arguments, tool: tool, keepingNote: true)
        // Other Foods bring their own figures: those of the old ones must not stay behind under the new names.
        let hasNewFoods = fields.foods?.isEmpty == false
        if hasNewFoods {
            guard fields.carbs != nil else { throw ToolError("carbs_g is required: the carbs of these foods are not all known") }
            if fields.note == nil, let was = old.foods, !was.isEmpty, old.summary == foodNames(was) { fields.note = fields.foods.map(foodNames) }
        }
        let time = try arguments.date("time", in: clock) ?? old.timestamp
        let state = fields.state ?? old.state
        if time != old.timestamp || state != old.state { try checkMealTime(time, state: state, now: tool.now) }
        let meal = Meal(
            id: old.id,
            timestamp: time,
            carbsGrams: fields.carbs ?? old.carbsGrams,
            summary: fields.note ?? old.summary,
            estimatedCarbsGrams: old.estimatedCarbsGrams,
            fatGrams: fields.fat ?? (hasNewFoods ? nil : old.fatGrams),
            proteinGrams: fields.protein ?? (hasNewFoods ? nil : old.proteinGrams),
            energyKcal: fields.kcal ?? (hasNewFoods ? nil : old.energyKcal),
            absorption: old.absorption,
            carbAbsorption: fields.absorption ?? old.carbAbsorption,
            state: state,
            plan: old.plan,
            fibreGrams: fields.fibre ?? (hasNewFoods ? nil : old.fibreGrams),
            foods: fields.foods ?? old.foods
        )
        guard meal != old else { return "Nothing to change: " + MCPTools.mealLine(old, clock: clock, glooko: nil) }
        try await store(tool, kind: AccountData.mealKind, id: meal.id.uuidString, payload: meal)
        return "Updated: " + MCPTools.mealLine(meal, clock: clock, glooko: nil)
    }

    static let deleteMeal = MCPTool(
        name: "delete_meal",
        title: "Delete a meal",
        description: "Deletes a Meal (id from get_meals) on every device and in Glooko.",
        properties: MCPTools.timeZoneProperty.merging(["id": Schema.string("The Meal's id.")]) { $1 },
        required: ["id"],
        readOnly: false,
        destructive: true
    ) { tool, arguments in
        let (clock, _) = try await MCPTools.context(tool, arguments)
        let meal = try await existingMeal(tool, arguments)
        try await delete(tool, kind: AccountData.mealKind, id: meal.id.uuidString)
        return "Deleted: " + MCPTools.mealLine(meal, clock: clock, glooko: nil)
    }

    static let logDose = MCPTool(
        name: "log_dose",
        title: "Log a manual insulin dose",
        description: """
        Logs an injection the user has taken, as a manual Dose (like entering it in the app), before the pen is scanned or synced. \
        It counts toward Insulin on Board at once and goes to Glooko; when the pen Dose arrives (same kind and units within 20 min) \
        it replaces this one everywhere. Only for a dose the user says they took. Refuses one with the same kind and units within \
        10 minutes of another Dose unless allow_duplicate is true.
        """,
        properties: MCPTools.timeZoneProperty.merging([
            "kind": Schema.string("bolus (rapid-acting) or basal (long-acting).", enum: ["bolus", "basal"]),
            "units": Schema.number("Units injected."),
            "time": Schema.string("When it was injected, ISO 8601. Defaults to now."),
            "insulin_name": Schema.string("e.g. NovoRapid, Fiasp, Tresiba. Defaults to the last one used for this kind."),
            "allow_duplicate": Schema.boolean("Log even if a Dose with the same kind and units is within 10 minutes."),
        ]) { $1 },
        required: ["kind", "units"],
        readOnly: false
    ) { tool, arguments in
        let (clock, glooko) = try await MCPTools.context(tool, arguments)
        guard let kind = try arguments.choice("kind", ["bolus", "basal"]).flatMap(InsulinKind.init(rawValue:)) else { throw ToolError("kind is required") }
        guard let units = try arguments.number("units") else { throw ToolError("units is required") }
        guard units > 0, units <= 100 else { throw ToolError("units must be more than 0 and at most 100") }
        let time = try arguments.date("time", in: clock) ?? tool.now
        guard time <= tool.now.addingTimeInterval(5 * 60) else { throw ToolError("A Dose cannot be in the future; log it once it is taken.") }
        guard time >= tool.now.addingTimeInterval(-30 * 86400) else { throw ToolError("time is more than 30 days ago") }
        let history = try await tool.data.history(in: time.addingTimeInterval(-30 * 86400)...time.addingTimeInterval(duplicateWindow), glooko: glooko)
        if try arguments.bool("allow_duplicate") != true {
            let nearby = history.allDoses().filter { !$0.isLeftOut && abs($0.timestamp.timeIntervalSince(time)) <= duplicateWindow }
            if let same = nearby.first(where: { $0.kind == kind && abs($0.units - units) < 0.01 }) {
                throw ToolError("Not logged: a \(kind.rawValue) of \(formatUnits(units)) u is already at \(clock.format(same.timestamp, "HH:mm")) (\(same.isManual ? "manual, id \(same.id)" : "from the pen")). Pass allow_duplicate if this is another injection.")
            }
        }
        let name = try arguments.string("insulin_name").map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? history.latestInsulinName(kind: kind, now: time)
        let dose = InsulinDose.manual(kind: kind, units: units, timestamp: time, insulinName: name)
        try await store(tool, kind: AccountData.manualDoseKind, id: dose.id, payload: dose)
        return "Logged \(kind.rawValue) \(formatUnits(units)) u\(name.map { " \($0)" } ?? "") at \(clock.format(time, "EEE HH:mm")) as a manual Dose, id \(dose.id)."
    }

    static let deleteDose = MCPTool(
        name: "delete_dose",
        title: "Delete a manual dose",
        description: "Deletes a manual Dose (id `manual-…` from get_doses) on every device and in Glooko. Pen Doses cannot be deleted here: one scanned in Sugarbar can be left out in the app (Settings, Pens), others come from Glooko.",
        properties: MCPTools.timeZoneProperty.merging(["id": Schema.string("The manual Dose's id, manual-….")]) { $1 },
        required: ["id"],
        readOnly: false,
        destructive: true
    ) { tool, arguments in
        let (clock, _) = try await MCPTools.context(tool, arguments)
        guard let id = try arguments.string("id"), !id.isEmpty else { throw ToolError("id is required") }
        guard id.hasPrefix("manual-") else {
            throw ToolError("Only manual Doses (id manual-…) can be deleted. A pen Dose scanned in Sugarbar can be left out in the app (Settings, Pens); others come from Glooko.")
        }
        guard let stored = try await tool.data.record(kind: AccountData.manualDoseKind, id: id), !stored.deleted,
              let dose = try? stored.payload.decode(InsulinDose.self)
        else { throw ToolError("No manual Dose with id \(id).") }
        try await delete(tool, kind: AccountData.manualDoseKind, id: id)
        return "Deleted manual \(dose.kind.rawValue) \(formatUnits(dose.units)) u at \(clock.format(dose.timestamp, "EEE HH:mm"))."
    }

    static let proposeTherapySettings = MCPTool(
        name: "propose_therapy_settings",
        title: "Propose a carb ratio or insulin sensitivity",
        description: """
        Proposes new working values for the carb ratio and/or insulin sensitivity, with the reason, for the user to approve or \
        reject in the app (Settings → Therapy Settings). Nothing changes until they approve it there; approving keeps a Therapy \
        Settings version and a change log entry with the reason. Only when the user asked for the proposal. A new proposal \
        replaces one still waiting. Check get_learned_therapy first for the working values and the evidence.
        """,
        properties: [
            "carb_ratio": Schema.number("Grams of carbs one unit of bolus covers (\(formatRange(TherapySettings.carbRatioRange)))."),
            "insulin_sensitivity": Schema.number("mmol/L one unit of bolus lowers glucose (\(formatRange(TherapySettings.sensitivityRange)))."),
            "reason": Schema.string("Why, in a sentence or two; shown to the user and kept with the change (at most \(TherapyProposal.maximumReasonLength) characters)."),
        ],
        required: ["reason"],
        readOnly: false
    ) { tool, arguments in
        let carbRatio = try arguments.number("carb_ratio")
        let sensitivity = try arguments.number("insulin_sensitivity")
        let reason = try arguments.string("reason") ?? ""
        let settings = try await tool.data.settings()
        let proposal: TherapyProposal
        switch TherapyProposal.make(carbRatio: carbRatio, insulinSensitivity: sensitivity, reason: reason, against: settings.therapy, at: tool.now) {
        case let .success(made): proposal = made
        case let .failure(error): throw ToolError("Not proposed: \(error.message)")
        }
        let replaced = settings.visibleTherapyProposal
        try await store(tool, kind: TherapyProposalRecord.kind, id: "default", payload: TherapyProposalRecord(proposal: proposal))
        var text = "Proposed: \(proposal.changeSummary). It waits for the user to approve or reject it in the app; nothing changes until then."
        if let replaced { text += " It replaces the earlier proposal (\(replaced.changeSummary))." }
        return text
    }

    private static func formatRange(_ range: ClosedRange<Double>) -> String {
        "\(formatTherapyNumber(range.lowerBound))–\(formatTherapyNumber(range.upperBound))"
    }

    static func foodNames(_ foods: [MealFood]) -> String { foods.map(\.name).joined(separator: ", ") }

    struct MealFields {
        var carbs, fat, protein, kcal, fibre: Double?
        var foods: [MealFood]?
        var absorption: CarbAbsorption?
        var note: String?
        var state: MealState?

        init(_ arguments: ToolArguments) throws {
            carbs = try arguments.number("carbs_g")
            fat = try arguments.number("fat_g")
            protein = try arguments.number("protein_g")
            kcal = try arguments.number("kcal")
            fibre = try arguments.number("fibre_g")
            for (name, value) in [("carbs_g", carbs), ("fat_g", fat), ("protein_g", protein), ("fibre_g", fibre)] {
                if let value, !(0...1000).contains(value) { throw ToolError("\(name) must be between 0 and 1000") }
            }
            if let kcal, !(0...10000).contains(kcal) { throw ToolError("kcal must be between 0 and 10000") }
            absorption = try arguments.choice("absorption", CarbAbsorption.allCases.map(\.rawValue)).flatMap(CarbAbsorption.init(rawValue:))
            note = try arguments.string("note")?.trimmingCharacters(in: .whitespacesAndNewlines)
            state = try arguments.choice("state", ["eaten", "planned"]).flatMap(MealState.init(rawValue:))
        }

        /// Reads `foods` and fills in what the caller left out. A figure one of them lacks stays unknown.
        mutating func addFoods(_ arguments: ToolArguments, tool: ToolContext, keepingNote: Bool = false) async throws {
            guard let items = try arguments.objects("foods") else { return }
            guard items.count <= 30 else { throw ToolError("foods can hold at most 30 foods") }
            let known = items.isEmpty ? [] : try await tool.data.foods()
            var main: (food: Food, carbs: Double)?
            foods = try items.map { item in
                guard let id = try item.uuid("food_id") else { throw ToolError("each food needs a food_id from search_foods") }
                guard let food = known.first(where: { $0.id == id }) else { throw ToolError("No food with id \(id.uuidString).") }
                let (portions, grams) = (try item.number("portions"), try item.number("grams"))
                if portions != nil, grams != nil { throw ToolError("give portions or grams for a food, not both") }
                let amount = grams.map { FoodAmount($0, .gram) } ?? portions.map { FoodAmount($0, .portion) } ?? food.usualAmount
                guard amount.value > 0, amount.value <= (amount.unit == .gram ? 5000 : 50) else { throw ToolError("the amount of a food must be more than 0 and at most 50 portions or 5000 g") }
                let logged = food.logged(amount)
                if (logged.nutrients.carbsGrams ?? 0) >= (main?.carbs ?? 0) { main = (food, logged.nutrients.carbsGrams ?? 0) }
                return logged
            }
            guard let foods, let main else { return }
            let total = Nutrients.total(foods.map(\.nutrients))
            carbs = carbs ?? total.carbsGrams
            fat = fat ?? total.fatGrams
            protein = protein ?? total.proteinGrams
            kcal = kcal ?? total.energyKcal
            fibre = fibre ?? total.fibreGrams
            absorption = absorption ?? main.food.carbAbsorption
            if note == nil, !keepingNote { note = foodNames(foods) }
        }
    }

    static func checkMealTime(_ time: Date, state: MealState, now: Date) throws {
        if state == .eaten, time > now.addingTimeInterval(15 * 60) { throw ToolError("An eaten Meal cannot be in the future; log it as planned.") }
        if time > now.addingTimeInterval(2 * 86400) { throw ToolError("time is more than 2 days ahead") }
        if time < now.addingTimeInterval(-30 * 86400) { throw ToolError("time is more than 30 days ago") }
    }

    static func existingMeal(_ tool: ToolContext, _ arguments: ToolArguments) async throws -> Meal {
        guard let raw = try arguments.string("id"), let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)) else {
            throw ToolError("id must be a Meal id from get_meals")
        }
        guard let stored = try await tool.data.record(kind: AccountData.mealKind, id: id.uuidString), !stored.deleted,
              let meal = try? stored.payload.decode(Meal.self)
        else { throw ToolError("No Meal with id \(id.uuidString).") }
        return meal
    }

    static func store(_ tool: ToolContext, kind: String, id: String, payload: some Encodable) async throws {
        var batch = RecordBatch()
        try batch.append(kind: kind, id: id, updatedAt: tool.now, deleted: false, payload: JSONValue(encoding: payload))
        try await write(tool, batch)
    }

    static func delete(_ tool: ToolContext, kind: String, id: String) async throws {
        var batch = RecordBatch()
        try batch.append(kind: kind, id: id, updatedAt: tool.now, deleted: true, payload: .object([:]))
        try await write(tool, batch)
    }

    private static func write(_ tool: ToolContext, _ batch: RecordBatch) async throws {
        let data = tool.data
        try await data.db.withTransaction(logger: data.logger) { connection in
            try await Records.store(batch, accountId: data.accountId, on: connection, logger: data.logger, serverWrite: true)
        }
    }
}
