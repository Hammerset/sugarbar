import Foundation
import Testing

@testable import SugarbarCore

@MainActor
@Suite struct FoodSyncTests {
    private let clock = TestClock(Date(timeIntervalSince1970: 1_790_000_000))
    private let server = FakeSyncServer()

    private func device() -> SimulatedDevice { SimulatedDevice(server: server, clock: clock) }

    private func porridge(carbs: Double? = 45) -> Food {
        Food(name: "Porridge", nutrients: Nutrients(carbsGrams: carbs, fatGrams: 7), createdAt: clock.now)
    }

    @Test func foodsAndNotesReachTheOtherDeviceWithTheirUnknownsStillUnknown() async throws {
        let (phone, mac) = (device(), device())
        let food = porridge()
        let note = ContextNote(kind: .illness, text: "A cold", start: clock.now, isOngoing: true, createdAt: clock.now)
        phone.foods.upsert(food)
        phone.notes.upsert(note)
        try await phone.sync()
        try await mac.sync()
        #expect(mac.foods.load() == [food])
        #expect(mac.foods.load().first?.nutrients.proteinGrams == nil)
        #expect(mac.notes.load() == [note])
        #expect(mac.applied.contains { $0.personal })
    }

    @Test(arguments: [true, false])
    func theLaterEditOfAFoodWins(phoneFirst: Bool) async throws {
        let (phone, mac) = (device(), device())
        var food = porridge()
        phone.foods.upsert(food)
        try await phone.sync()
        try await mac.sync()
        clock.advance(60)
        food.nutrients.carbsGrams = 50
        phone.foods.upsert(food)
        phone.engine.recordLocalChanges()
        clock.advance(60)
        food.nutrients.carbsGrams = 60
        mac.foods.upsert(food)
        mac.engine.recordLocalChanges()
        for each in phoneFirst ? [phone, mac, phone] : [mac, phone, mac] { try await each.sync() }
        #expect(phone.foods.load().map(\.nutrients.carbsGrams) == [60])
        #expect(mac.foods.load() == phone.foods.load())
    }

    @Test func aDeletedFoodStaysDeletedAndMealsKeepWhatTheyLogged() async throws {
        let (phone, mac) = (device(), device())
        let food = porridge()
        let meal = Meal(timestamp: clock.now, carbsGrams: 45, summary: "Porridge", foods: [food.logged(FoodAmount(1, .portion))])
        phone.foods.upsert(food)
        phone.meals.upsert(meal)
        try await phone.sync()
        try await mac.sync()
        clock.advance(60)
        mac.foods.delete(id: food.id)
        try await mac.sync()
        try await phone.sync()
        try await mac.sync()
        #expect(phone.foods.load().isEmpty)
        #expect(mac.foods.load().isEmpty)
        #expect(mac.foods.deletedIds().isEmpty)
        #expect(phone.meals.load() == [meal])
        #expect(server.record(kind: "food", id: food.id.uuidString)?.deleted == true)
    }

    @Test func aMissingFoodIsFetchedAgainInsteadOfDeleted() async throws {
        let phone = device()
        let food = porridge()
        phone.foods.upsert(food)
        try await phone.sync()
        phone.foods = FoodStore()
        phone.relaunch()
        try await phone.sync()
        #expect(phone.foods.load() == [food])
        #expect(server.record(kind: "food", id: food.id.uuidString)?.deleted == false)
    }

    @Test func anOlderServerStillSyncsEverythingElseAndGetsTheFoodsOnceUpdated() async throws {
        server.isFromBeforeFoods = true
        let phone = device()
        let food = porridge()
        let meal = Meal(timestamp: clock.now, carbsGrams: 45, summary: "Porridge", foods: [food.logged(FoodAmount(1, .portion))])
        phone.foods.upsert(food)
        phone.meals.upsert(meal)
        try await phone.sync()
        #expect(server.record(kind: "meal", id: meal.id.uuidString) != nil)
        #expect(server.record(kind: "food", id: food.id.uuidString) == nil)
        #expect(phone.engine.status.pendingCount == 1)
        #expect(phone.engine.status.lastError == nil)
        #expect(server.requests.filter { $0.hasSuffix("/v1/sync") }.count < 6)

        server.isFromBeforeFoods = false
        try await phone.sync()
        #expect(server.record(kind: "food", id: food.id.uuidString) != nil)
        #expect(phone.engine.status.pendingCount == 0)
    }

    @Test func aServerPutBackToAnOlderVersionBlocksSyncOnlyOnce() async throws {
        let phone = device()
        phone.foods.upsert(porridge())
        try await phone.sync()
        server.isFromBeforeFoods = true
        clock.advance(60)
        phone.foods.upsert(Food(name: "Banana", createdAt: clock.now))
        await #expect(throws: SyncError.self) { try await phone.sync() }
        try await phone.sync()
        #expect(phone.engine.status.pendingCount == 1)
    }

    /// The app was updated on a device whose older version had already read past the Foods.
    @Test func anUpdatedAppFetchesWhatItsOlderVersionSkipped() async throws {
        let (phone, mac) = (device(), device())
        let food = porridge()
        phone.foods.upsert(food)
        phone.settings.save({ var s = phone.settings.load(); s.foodForecast.isEnabled = true; return s }())
        try await phone.sync()
        try await mac.sync()
        var old = try #require(mac.stateStore.load())
        for kind in SyncKind.allCases where kind.needsServerSupport {
            old.index[kind] = nil
            old.scannedKinds.remove(kind)
        }
        mac.stateStore.save(old)
        mac.foods = FoodStore()
        mac.settings = InMemorySettingsStore()
        mac.relaunch()
        try await mac.sync()
        #expect(mac.foods.load() == [food])
        #expect(mac.settings.load().foodForecast.isEnabled)
    }

    @Test func anEditByAnOlderAppKeepsTheFoodsOnAMeal() async throws {
        let (phone, mac) = (device(), device())
        let food = porridge()
        let meal = Meal(timestamp: clock.now, carbsGrams: 45, summary: "Porridge", fibreGrams: 6, foods: [food.logged(FoodAmount(1, .portion))])
        phone.meals.upsert(meal)
        try await phone.sync()
        try await mac.sync()
        clock.advance(60)
        // What an app that has never heard of Foods writes back after changing the carbs.
        let edited = Meal(id: meal.id, timestamp: meal.timestamp, carbsGrams: 60, summary: "Porridge, big bowl")
        server.serverWrite(kind: "meal", id: meal.id.uuidString, at: clock.now, payload: try JSONValue(encoding: edited))
        clock.advance(60)
        try await phone.sync()
        try await phone.sync()
        try await mac.sync()
        for each in [phone, mac] {
            #expect(each.meals.load().first?.carbsGrams == 60)
            #expect(each.meals.load().first?.foods == meal.foods)
            #expect(each.meals.load().first?.fibreGrams == 6)
        }
        #expect(phone.engine.status.pendingCount == 0)
    }

    @Test func takingTheFoodsOffAMealIsNotUndone() async throws {
        let (phone, mac) = (device(), device())
        let meal = Meal(timestamp: clock.now, carbsGrams: 45, summary: "Porridge", foods: [porridge().logged(FoodAmount(1, .portion))])
        phone.meals.upsert(meal)
        try await phone.sync()
        try await mac.sync()
        clock.advance(60)
        mac.meals.upsert(Meal(id: meal.id, timestamp: meal.timestamp, carbsGrams: 45, summary: "Porridge", foods: []))
        try await mac.sync()
        try await phone.sync()
        #expect(phone.meals.load().first?.foods == [])
    }

    @Test func theForecastSwitchSyncs() async throws {
        let (phone, mac) = (device(), device())
        try await phone.sync()
        try await mac.sync()
        #expect(!mac.settings.load().foodForecast.isEnabled)
        clock.advance(60)
        phone.settings.save({ var s = phone.settings.load(); s.foodForecast.isEnabled = true; return s }())
        try await phone.sync()
        try await mac.sync()
        #expect(mac.settings.load().foodForecast.isEnabled)
    }

    @Test func mealsFromBeforeFoodsAreNotSentAgain() throws {
        let old = Data(#"{"id":"6F1C7A0E-3D0B-4C64-9F0C-0D9C3C1B2A11","timestamp":780000000,"carbsGrams":40,"summary":"pasta","carbAbsorption":"normal"}"#.utf8)
        let meal = try JSONDecoder().decode(Meal.self, from: old)
        let written = try #require(String(data: JSONEncoder().encode(meal), encoding: .utf8))
        #expect(meal.foods == nil)
        #expect(!written.contains("foods"))
        #expect(!written.contains("fibre"))
    }
}
