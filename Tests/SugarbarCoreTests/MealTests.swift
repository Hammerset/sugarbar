import Foundation
import Testing

@testable import SugarbarCore

@Suite struct MealTests {
    @Test func windowsTotalsAndFindsNearbyMeals() {
        let now = Date(timeIntervalSince1970: 1_791_800_000)
        let logged = [
            Meal(timestamp: now.addingTimeInterval(-5 * 3600), carbsGrams: 40, summary: "Breakfast"),
            Meal(timestamp: now.addingTimeInterval(-3 * 3600), carbsGrams: 55, summary: "Lunch"),
            Meal(timestamp: now.addingTimeInterval(-600), carbsGrams: 12.4, summary: "Snack"),
        ]
        let recent = meals(logged, within: .fourHours, of: now)
        #expect(recent.map(\.summary) == ["Lunch", "Snack"])
        #expect(carbTotal(recent) == 67.4)
        #expect(meals(near: now.addingTimeInterval(-500), in: logged, tolerance: 300).map(\.summary) == ["Snack"])
        #expect(meals(near: now.addingTimeInterval(-1000), in: logged, tolerance: 300).isEmpty)
        #expect(formatGrams(12.4) == "12")
    }

    @Test func storeRoundTripsMeals() {
        let suite = "sugarbar.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = UserDefaultsMealStore(defaults: defaults)
        #expect(store.load().isEmpty)

        let meal = Meal(timestamp: Date(timeIntervalSince1970: 1_791_800_000), carbsGrams: 40, summary: "Breakfast")
        store.save([meal])
        #expect(store.load() == [meal])
    }

    @Test func upsertEditsInPlaceKeepsTimeOrderAndDeleteRemovesById() {
        let store = InMemoryMealStore()
        let start = Date(timeIntervalSince1970: 1_791_800_000)
        let breakfast = Meal(timestamp: start, carbsGrams: 40, summary: "Breakfast")
        let lunch = Meal(timestamp: start.addingTimeInterval(4 * 3600), carbsGrams: 55, summary: "Lunch")
        store.upsert(lunch)
        #expect(store.upsert(breakfast).map(\.summary) == ["Breakfast", "Lunch"])

        let movedBreakfast = Meal(id: breakfast.id, timestamp: start.addingTimeInterval(5 * 3600), carbsGrams: 45, summary: "Late breakfast")
        #expect(store.upsert(movedBreakfast) == [lunch, movedBreakfast])

        #expect(store.delete(id: lunch.id) == [movedBreakfast])
        #expect(store.delete(id: UUID()) == [movedBreakfast])
    }
}

@Suite struct MealPlanningTests {
    private let now = Date(timeIntervalSince1970: 1_794_488_820)

    @Test func decodesMealsSavedBeforePlanningAsEaten() throws {
        let stored = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","timestamp":800000000,"carbsGrams":45,"summary":"Oatmeal"}]"#
        let meal = try #require(try JSONDecoder().decode([Meal].self, from: Data(stored.utf8)).first)
        #expect(meal.isEaten)
        #expect(meal.carbsGrams == 45)
        #expect(meal.estimatedCarbsGrams == nil && meal.fatGrams == nil && meal.plan == nil && meal.absorption == nil && meal.carbAbsorption == .normal)

        let planned = Meal(
            timestamp: now, carbsGrams: 60, summary: "Pizza", estimatedCarbsGrams: 62, fatGrams: 28, proteinGrams: 24,
            energyKcal: 610, absorption: .slow, state: .planned,
            plan: MealPlan(carbsGrams: 60, units: 6, takenUnits: 4, suggestedUnits: 6, laterNote: "2 u about 60 min after starting to eat")
        )
        let roundTripped = try JSONDecoder().decode(Meal.self, from: JSONEncoder().encode(planned))
        #expect(roundTripped == planned)
        #expect(roundTripped.plan?.remainingUnits == 2)
    }

    @Test func plannedMealsNeverCountAsEaten() throws {
        let eaten = Meal(timestamp: now.addingTimeInterval(-3600), carbsGrams: 40, summary: "Toast", fatGrams: 9)
        let planned = Meal(timestamp: now.addingTimeInterval(-600), carbsGrams: 80, summary: "Pasta", state: .planned, plan: MealPlan(carbsGrams: 80, units: 8, takenUnits: 8))
        let all = [eaten, planned]

        #expect(meals(all, within: .fourHours, of: now) == [eaten])
        #expect(carbTotal(all) == 40)

        let readings = (0...15).map { Reading(value: 7, timestamp: now.addingTimeInterval(Double(-$0) * 60), trend: .stable) }
        let therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)
        let withPlan = try #require(forecast(readings: readings, doses: [], meals: all, therapy: therapy, thresholds: .standard, sensorActivation: nil, now: now))
        let withoutPlan = try #require(forecast(readings: readings, doses: [], meals: [eaten], therapy: therapy, thresholds: .standard, sensorActivation: nil, now: now))
        #expect(withPlan == withoutPlan)

    }
}
