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

@Suite struct FoodLearningTests {
    private func adjusted(size: Double = 1.4, time: Double = 1, days: Int = 12) -> SyntheticFoodHistory {
        SyntheticFoodHistory(size: size, time: time, days: days)
    }

    @Test func aFoodThatActsAsLoggedGetsNoAdjustment() {
        let history = SyntheticFoodHistory(days: 14)
        #expect(learnFood(history.food, in: history.data()).verdict == .asExpected)
    }

    @Test func fewOccasionsProposeNothingHoweverClear() {
        for days in 0...5 {
            let history = adjusted(days: days)
            let learning = learnFood(history.food, in: history.data())
            #expect(learning.verdict == .notEnough(clean: days, needed: 6))
        }
    }

    @Test func aClearFoodIsProposedShrunkAndBounded() throws {
        let history = adjusted(size: 1.2)
        let proposal = try #require(learnFood(history.food, in: history.data()).proposal)
        // 12 occasions count for three quarters of the 20% found.
        #expect(proposal.carbFactor == 1.15)
        #expect(proposal.backtest.errorWith < proposal.backtest.errorWithout)
        #expect(proposal.backtest.occasions == 9)
        let extreme = adjusted(size: 1.5, days: 40)
        #expect(learnFood(extreme.food, in: extreme.data()).proposal?.carbFactor == FoodAdjustment.carbFactorRange.upperBound)
        let slow = adjusted(size: 1, time: 1.5, days: 20)
        let slower = try #require(learnFood(slow.food, in: slow.data()).proposal)
        #expect(slower.timeFactor > 1.2 && slower.timeFactor <= FoodAdjustment.timeFactorRange.upperBound)
    }

    @Test func aDecodedAdjustmentIsBoundedToo() throws {
        let history = adjusted()
        let proposal = try #require(learnFood(history.food, in: history.data()).proposal)
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(proposal)) as? [String: Any])
        fields["carbFactor"] = 9
        fields["timeFactor"] = 0.01
        let decoded = try JSONDecoder().decode(FoodAdjustment.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(decoded.carbFactor == 1.25)
        #expect(decoded.timeFactor == 0.7)
    }

    @Test func nothingIsLearnedWithoutTherapySettings() {
        let history = adjusted()
        #expect(learnFood(history.food, in: history.data(settings: Settings.default)).verdict == .needsTherapySettings)
    }

    /// Each occasion is judged only by what came before it: changing the last day cannot change earlier results.
    @Test func theBacktestUsesNoLaterData() throws {
        let history = adjusted(days: 10)
        let data = history.data()
        let rules = FoodResponseRules.default
        let options = FoodLearningOptions.default
        let occasions = foodOccasions(history.food, in: data).reversed().filter(\.isClean)
        let upToDay6 = Array(occasions.prefix(7))
        let before = try #require(backtestFood(upToDay6, data: data, rules: rules, options: options))
        let cutoff = history.mealTime(7)
        let changed = FoodResponseData(
            readings: data.readings.map { $0.timestamp < cutoff ? $0 : Reading(value: 15, timestamp: $0.timestamp, trend: .notDetermined) },
            doses: data.boluses, meals: data.meals, notes: [], settings: data.settings, now: data.now, calendar: data.calendar
        )
        #expect(backtestFood(upToDay6, data: changed, rules: rules, options: options) == before)
        // And the first tested occasion has only the three before it to learn from.
        #expect(before.occasions == 4)
    }

    @Test func noiseAloneIsRarelyProposed() {
        var proposed = 0
        for seed in 1...30 {
            let history = SyntheticFoodHistory(days: 10, dayVariation: 0.2, sensorNoise: 0.4, seed: UInt64(seed))
            if learnFood(history.food, in: history.data()).proposal != nil { proposed += 1 }
        }
        #expect(proposed <= 4, "\(proposed) of 30")
    }
}

@Suite struct FoodEffectTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)

    private var settings: Settings {
        var settings = Settings.default
        settings.therapy = therapy
        settings.foodForecast.isEnabled = true
        return settings
    }

    private func food(carbFactor: Double = 1.2, timeFactor: Double = 1) -> Food {
        var food = Food(name: "Porridge", nutrients: Nutrients(carbsGrams: 45))
        food.adjustment = FoodAdjustment(
            carbFactor: carbFactor, timeFactor: timeFactor, absorption: .normal, basis: FoodAdjustmentBasis(therapy, absorption: .normal, food: food)!, occasions: 8,
            backtest: FoodBacktest(occasions: 5, errorWithout: 2, errorWith: 1, improved: 5, missedLowsWithout: 0, missedLowsWith: 0), learnedAt: now
        )
        return food
    }

    private func run(_ food: Food, settings: Settings? = nil, units: Double = 4.5, minutesAgo: Double = 0, carbs: Double = 45, start: Double = 7, planned: Bool = false) throws -> Forecast {
        let history = InMemoryHistoryStore()
        history.append(readings: stride(from: 60, through: 0, by: -5).map { Reading(value: start, timestamp: now.addingTimeInterval(-Double($0) * 60), trend: .stable) })
        history.append(doses: [InsulinDose(kind: .bolus, units: units, timestamp: now.addingTimeInterval(-minutesAgo * 60), insulinName: nil, deviceName: nil)])
        // A plan still ahead, or a Meal already eaten.
        let meal = Meal(
            timestamp: now.addingTimeInterval(planned ? 1800 : -minutesAgo * 60), carbsGrams: carbs, summary: "",
            state: planned ? .planned : .eaten, plan: planned ? MealPlan(carbsGrams: 45, units: 4.5) : nil, foods: [food.logged(FoodAmount(1, .portion))]
        )
        return try #require(forecastFromHistory(history, meals: [meal], sensorActivation: nil, settings: settings ?? self.settings, now: now, foods: [food]))
    }

    @Test func offByDefault() throws {
        #expect(!Settings.default.foodForecast.isEnabled)
        var off = settings
        off.foodForecast = .default
        let result = try run(food(), settings: off)
        #expect(result.foodEffects.isEmpty)
        #expect(result == (try run(Food(name: "Porridge", nutrients: Nutrients(carbsGrams: 45)))))
        #expect(food().adjustmentPause(off) == .turnedOff)
    }

    @Test func anApprovedAdjustmentMovesTheForecastAndSaysSo() throws {
        let plain = try run(Food(name: "Porridge", nutrients: Nutrients(carbsGrams: 45)))
        let adjusted = try run(food())
        #expect(abs(adjusted.eventual - plain.eventual - 2.25) < 0.01)
        #expect(adjusted.foodEffects.map(\.text) == ["Porridge acts like 1.2× its carbs"])
        #expect(adjusted.carbsOnBoard == plain.carbsOnBoard)
        #expect(adjusted.insulinOnBoard == plain.insulinOnBoard)
    }

    @Test func itNeverHidesAPredictedLow() throws {
        let plain = try run(Food(name: "Porridge", nutrients: Nutrients(carbsGrams: 45)), units: 6.5)
        let adjusted = try run(food(), units: 6.5)
        let low = try #require(plain.lowWarningCrossing)
        #expect(adjusted.lowCrossing != low)
        #expect(adjusted.lowWarningCrossing == low)
        #expect(adjusted.lowestWarningValue(within: 7200) == plain.lowestWarningValue(within: 7200))
    }

    @Test func itCanAddALowWarning() throws {
        let plain = try run(Food(name: "Porridge", nutrients: Nutrients(carbsGrams: 45)), units: 5)
        let adjusted = try run(food(carbFactor: 0.75), units: 5)
        #expect(adjusted.lowWarningCrossing != nil)
        #expect(adjusted.lowWarningCrossing! < plain.lowWarningCrossing ?? .distantFuture)
    }

    @Test func aPlanStillDoesNotHideALow() throws {
        let result = try run(food(), units: 5, planned: true)
        #expect(result.lowCrossing == nil)
        #expect(result.lowWarningCrossing != nil)
    }

    @Test func itPausesWhenWhatItWasLearnedWithChanges() throws {
        var changed = settings
        changed.therapy.carbRatio = 12
        #expect(food().adjustmentPause(changed) == .settingsChanged)
        #expect(try run(food(), settings: changed).foodEffects.isEmpty)
        let meal = Meal(timestamp: now, carbsGrams: 45, summary: "", carbAbsorption: .slow, foods: [food().logged(FoodAmount(1, .portion))])
        #expect(food().effect(on: meal, settings: settings) == nil)
        #expect(try run(food(), carbs: 80).foodEffects.isEmpty)
        var corrected = food()
        corrected.nutrients.carbsGrams = 60
        #expect(corrected.adjustmentPause(settings) == .figuresChanged)
        #expect(try run(corrected, carbs: 60).foodEffects.isEmpty)
    }

    @Test func theSnapshotShowsTheFoodAndTheAdjustment() throws {
        let food = food()
        let forecast = try run(food)
        let text = claudeSnapshot(
            readings: [], doses: [], meals: [Meal(timestamp: now, carbsGrams: 45, summary: "Porridge", foods: [food.logged(FoodAmount(1, .portion))])],
            latest: nil, sensorActivation: nil, forecast: forecast, forecastReview: nil, settings: settings, foods: [food],
            notes: [ContextNote(kind: .illness, text: "A cold", start: now.addingTimeInterval(-3600), isOngoing: true)], suggestions: [], window: .fourHours, now: now
        )
        #expect(text.contains("## Personal context"))
        #expect(text.contains("Illness"))
        #expect(text.contains("Approved food adjustments counted in this Forecast: \"Porridge\" acts like 1.2× its carbs"))
        #expect(text.contains("unknown: fat, protein, fibre, energy"))
        #expect(text.contains(personalTextNotice))
    }
}
