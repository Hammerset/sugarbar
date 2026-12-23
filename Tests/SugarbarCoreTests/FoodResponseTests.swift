import Foundation
import Testing

@testable import SugarbarCore

private func remade(_ meal: Meal, carbs: Double? = nil, foods: [MealFood]? = nil, plan: MealPlan? = nil) -> Meal {
    Meal(id: meal.id, timestamp: meal.timestamp, carbsGrams: carbs ?? meal.carbsGrams, summary: meal.summary, state: plan == nil ? .eaten : .planned, plan: plan, foods: foods ?? meal.foods)
}

@Suite struct FoodResponseTests {
    private let history = SyntheticFoodHistory()

    private func occasion(_ data: FoodResponseData, day: Int = 5) throws -> FoodOccasion {
        try #require(foodOccasions(history.food, in: data).first { $0.meal.timestamp == history.mealTime(day) })
    }

    @Test func measuresRisePeakAndDifferenceFromTheModel() throws {
        var bigger = history
        bigger.size = 1.2
        let result = try occasion(bigger.data())
        #expect(result.isClean)
        #expect(result.baseline == 7)
        #expect(result.glucoseAtHour.count == 4)
        // 45 g acting like 54 g is 9 g more at 0.25 mmol/L each.
        #expect(abs(try #require(result.differenceAtHour[4]) - 2.25) < 0.05)
        #expect(try #require(result.rise) > 0)
        let plain = try occasion(history.data())
        #expect(abs(try #require(plain.differenceAtHour[4])) < 0.05)
    }

    @Test func eachConfounderIsNamedAndKeptOutOfLearning() throws {
        let start = history.mealTime(5)
        func bolus(_ units: Double, _ minutes: Double) -> InsulinDose {
            InsulinDose(kind: .bolus, units: units, timestamp: start.addingTimeInterval(minutes * 60), insulinName: nil, deviceName: nil)
        }
        func meal(_ minutes: Double) -> Meal { Meal(timestamp: start.addingTimeInterval(minutes * 60), carbsGrams: 20, summary: "snack") }
        var excluded = history.settings
        excluded.therapyLearning.setExcluded(dayKey(start, calendar: SyntheticFoodHistory.calendar), reason: .sick)
        let cases: [(OccasionIssue, FoodResponseData)] = [
            (.otherMeal, history.data(extraMeals: [meal(60)])),
            (.otherMeal, history.data(extraMeals: [meal(-60)])),
            (.laterBolus, history.data(extraDoses: [bolus(2, 90)])),
            (.earlierBolus, history.data(extraDoses: [bolus(4, -120)])),
            (.excludedDay, history.data(settings: excluded)),
            (.notedEvent, history.data(notes: [ContextNote(kind: .exercise, text: "Run", start: start.addingTimeInterval(-6 * 3600))])),
            (.notedEvent, history.data(notes: [ContextNote(kind: .other, text: "Half eaten", mealId: UUID(uuidString: "00000000-0000-0000-0001-000000000005"), leavesOutMeals: true)])),
        ]
        for (issue, data) in cases {
            let result = try occasion(data)
            #expect(result.issues.contains(issue), "\(issue)")
            #expect(try occasion(data, day: 2).isClean, "\(issue) must not touch other days")
        }
    }

    @Test func sharedMealsAndOtherFiguresAreLeftOut() throws {
        let shared = try occasion(history.data {
            let juice = MealFood(foodId: UUID(), name: "Juice", amount: FoodAmount(1, .portion), nutrients: Nutrients(carbsGrams: 30))
            $0[5] = remade($0[5], carbs: 75, foods: $0[5].foods! + [juice])
        })
        #expect(shared.issues.contains(.sharedMeal))
        let edited = try occasion(history.data { $0[5] = remade($0[5], carbs: 70) })
        #expect(!edited.isClean)
    }

    @Test func gapsMissingBolusesAndRecentMealsAreLeftOut() throws {
        let full = history.data()
        let start = history.mealTime(5)
        func rebuilt(readings: [Reading]? = nil, doses: [InsulinDose]? = nil, now: Date? = nil) -> FoodResponseData {
            FoodResponseData(readings: readings ?? full.readings, doses: doses ?? full.boluses, meals: full.meals, notes: [], settings: full.settings, now: now ?? full.now, calendar: full.calendar)
        }
        let gap = start.addingTimeInterval(1800)...start.addingTimeInterval(3600)
        #expect(try occasion(rebuilt(readings: full.readings.filter { !gap.contains($0.timestamp) })).issues == [.sensorGap])
        #expect(try occasion(rebuilt(doses: full.boluses.filter { $0.timestamp != start })).issues.contains(.noBolus))
        #expect(try occasion(rebuilt(now: start.addingTimeInterval(5 * 3600))).issues == [.tooRecent])
    }

    @Test func aLaterCorrectionEndsTheOccasionEarly() throws {
        let start = history.mealTime(5)
        let correction = InsulinDose(kind: .bolus, units: 2, timestamp: start.addingTimeInterval(150 * 60), insulinName: nil, deviceName: nil)
        let result = try occasion(history.data(extraDoses: [correction]))
        #expect(result.isClean)
        #expect(result.cleanUntil == correction.timestamp)
        #expect(result.glucoseAtHour[3] == nil)
    }

    /// Dropping lows would leave only the times the Food raised glucose most.
    @Test func aLowCountsAsAnOutcome() throws {
        var low = history
        low.bolusUnits = 7
        let result = try occasion(low.data())
        let firstLow = try #require(result.firstLow)
        #expect(result.isClean)
        #expect(result.cleanUntil == firstLow)
        #expect(FoodResponseSummary([result]).lows == 1)
    }

    @Test func aPlannedMealIsNoOccasion() {
        let data = history.data { $0[5] = remade($0[5], plan: MealPlan(carbsGrams: 45, units: 4.5)) }
        #expect(foodOccasions(history.food, in: data).count == 9)
    }
}

@Suite struct FoodInTheForecastTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private var settings: Settings {
        var settings = Settings.default
        settings.therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)
        return settings
    }

    private func food() -> Food { Food(name: "Porridge", basis: .portion, nutrients: Nutrients(carbsGrams: 45)) }

    /// What is remembered about a Food informs the user and Claude; only the Meal's own carbs and speed count.
    @Test func foodsOnAMealDoNotMoveTheForecast() throws {
        let history = InMemoryHistoryStore()
        history.append(readings: stride(from: 60, through: 0, by: -5).map { Reading(value: 7, timestamp: now.addingTimeInterval(-Double($0) * 60), trend: .stable) })
        func run(_ foods: [MealFood]?) throws -> Forecast {
            let meal = Meal(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, timestamp: now, carbsGrams: 45, summary: "", foods: foods)
            return try #require(forecastFromHistory(history, meals: [meal], sensorActivation: nil, settings: settings, now: now))
        }
        #expect(try run([food().logged(FoodAmount(1, .portion))]) == run(nil))
    }

    @Test func theSnapshotShowsTheFoodAndTheContext() throws {
        let food = food()
        let text = claudeSnapshot(
            readings: [], doses: [], meals: [Meal(timestamp: now, carbsGrams: 45, summary: "Porridge", foods: [food.logged(FoodAmount(1, .portion))])],
            latest: nil, sensorActivation: nil, forecast: nil, forecastReview: nil, settings: settings, foods: [food],
            notes: [ContextNote(kind: .illness, text: "A cold", start: now.addingTimeInterval(-3600), isOngoing: true)], suggestions: [], window: .fourHours, now: now
        )
        #expect(text.contains("## Personal context"))
        #expect(text.contains("Illness"))
        #expect(text.contains("unknown: fat, protein, fibre, energy"))
        #expect(text.contains(personalTextNotice))
    }
}
