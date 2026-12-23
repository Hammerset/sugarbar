import Foundation
import Testing
import SugarbarCore
@testable import SugarbarUI

@Suite struct MealDraftFoodsTests {
    private let porridge = Food(name: "Porridge", basis: .portion, nutrients: Nutrients(carbsGrams: 45, fatGrams: 7), portionGrams: 300, carbAbsorption: .slow)
    private let stew = Food(name: "Stew")

    @Test func aFoodFillsInTheMeal() throws {
        var draft = MealDraft()
        draft.add(porridge)
        #expect(draft.carbsGrams == 45 && draft.fatGrams == 7 && draft.proteinGrams == nil)
        #expect(draft.summary == "Porridge" && draft.carbAbsorption == .slow)
        draft.setAmount(FoodAmount(150, .gram), of: porridge, at: 0)
        #expect(draft.carbsGrams == 22.5)
        let meal = try #require(draft.meal(state: .eaten))
        #expect(meal.foods?.first?.amount == FoodAmount(150, .gram))
        #expect(meal.fibreGrams == nil)
    }

    @Test func aFoodWithoutCarbsLeavesTheCarbsToTheUser() {
        var draft = MealDraft()
        draft.add(porridge)
        draft.add(stew)
        #expect(draft.hasUnknownFoodCarbs)
        #expect(draft.carbsGrams == 45)
        #expect(draft.fatGrams == nil)
        #expect(draft.summary == "Porridge, Stew")
    }

    @Test func editingAMealKeepsItsFoods() throws {
        let meal = Meal(timestamp: Date(), carbsGrams: 45, summary: "Breakfast", fibreGrams: 6, foods: [porridge.logged(FoodAmount(1, .portion))])
        var draft = MealDraft(editing: meal)
        draft.carbsGrams = 50
        let saved = try #require(draft.meal(state: .eaten))
        #expect(saved.foods == meal.foods && saved.fibreGrams == 6)
        draft.removeFood(at: 0)
        #expect(draft.meal(state: .eaten)?.foods == [])
        #expect(MealDraft(editing: Meal(timestamp: Date(), carbsGrams: 10, summary: "Old")).meal(state: .eaten)?.foods == nil)
    }

    @Test func aTypedMealBecomesAFoodOfItsOwnFigures() throws {
        var draft = MealDraft()
        draft.carbsGrams = 60
        draft.summary = "Lasagne"
        let food = draft.asFood()
        #expect(food.name == "Lasagne" && food.nutrients == Nutrients(carbsGrams: 60))
        draft.attach(food)
        let meal = try #require(draft.meal(state: .eaten))
        #expect(meal.foods?.first?.foodId == food.id && meal.matchesFigures(of: food))
    }
}
