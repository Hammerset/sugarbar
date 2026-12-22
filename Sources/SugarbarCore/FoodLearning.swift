import Foundation

/// What the user's own History says about a Food: every occasion and a summary of the clean ones.
/// It informs the user and Claude; it changes no Forecast and no Suggested Dose by itself.
public struct FoodLearning: Equatable, Sendable {
    public let foodId: UUID
    public let occasions: [FoodOccasion]
    public let summary: FoodResponseSummary
}

public func learnFood(_ food: Food, in data: FoodResponseData, rules: FoodResponseRules = .default) -> FoodLearning {
    let occasions = foodOccasions(food, in: data, rules: rules)
    return FoodLearning(foodId: food.id, occasions: occasions, summary: FoodResponseSummary(occasions))
}

public func learnFoods(_ foods: [Food], in data: FoodResponseData) -> [UUID: FoodLearning] {
    Dictionary(concurrentMap(foods) { ($0.id, learnFood($0, in: data)) }) { $1 }
}
