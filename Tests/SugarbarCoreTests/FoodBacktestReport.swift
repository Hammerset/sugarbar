import Foundation
import Testing

@testable import SugarbarCore

/// Measures Food Adjustments on made-up days: how often one is proposed, and whether it then helps on
/// 20 later days it never saw. `SUGARBAR_FOOD_BACKTEST=1 swift test --filter FoodBacktestReport` prints the table.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SUGARBAR_FOOD_BACKTEST"] != nil))
struct FoodBacktestReport {
    private struct Scenario: Sendable {
        let name: String
        let size: Double
        let time: Double
        let occasions: Int
        var variation = 0.2
        /// The user's settings against the ones the days were made with.
        var settingsError = 1.0
    }

    private struct Outcome: Sendable {
        var proposed = false
        var without: [Double] = []
        var with: [Double] = []
        var lows = 0
        var missedWithout = 0
        var missedWith = 0
        var missedGuarded = 0
    }

    private static let later = 20

    @Test func report() {
        var scenarios: [Scenario] = []
        for occasions in [8, 12, 20] {
            scenarios.append(Scenario(name: "as logged", size: 1, time: 1, occasions: occasions))
            scenarios.append(Scenario(name: "acts 1.25x", size: 1.25, time: 1, occasions: occasions))
            scenarios.append(Scenario(name: "acts 0.8x", size: 0.8, time: 1, occasions: occasions))
            scenarios.append(Scenario(name: "1.5x slower", size: 1, time: 1.5, occasions: occasions))
        }
        scenarios.append(Scenario(name: "as logged, noisy", size: 1, time: 1, occasions: 10, variation: 0.35))
        scenarios.append(Scenario(name: "as logged, ISF 15% off", size: 1, time: 1, occasions: 10, settingsError: 1.15))
        let seeds = 40
        print("scenario | occasions | proposed | error without -> with | better in | lows | missed without/with/warning")
        for scenario in scenarios {
            let outcomes = concurrentMap(Array(1001...(1000 + seeds))) { Self.run(scenario, seed: UInt64($0)) }
            let proposed = outcomes.filter(\.proposed)
            func mean(_ values: [Double]) -> Double { values.isEmpty ? .nan : values.reduce(0, +) / Double(values.count) }
            let better = proposed.filter { mean($0.with) < mean($0.without) }.count
            print("\(scenario.name) | \(scenario.occasions) | \(proposed.count)/\(seeds) | "
                + String(format: "%.2f -> %.2f", mean(proposed.flatMap(\.without)), mean(proposed.flatMap(\.with)))
                + " | \(better)/\(proposed.count) | \(proposed.map(\.lows).reduce(0, +)) | "
                + "\(proposed.map(\.missedWithout).reduce(0, +))/\(proposed.map(\.missedWith).reduce(0, +))/\(proposed.map(\.missedGuarded).reduce(0, +))")
        }
    }

    private static func run(_ scenario: Scenario, seed: UInt64) -> Outcome {
        let history = SyntheticFoodHistory(
            size: scenario.size, time: scenario.time, days: scenario.occasions + later,
            dayVariation: scenario.variation, sensorNoise: 0.3, baseline: 6.5, seed: seed
        )
        var settings = history.settings
        settings.therapy.insulinSensitivity = settings.therapy.insulinSensitivity! * scenario.settingsError
        let all = history.data(settings: settings)
        let cutoff = history.mealTime(scenario.occasions).addingTimeInterval(-3 * 3600)
        let known = FoodResponseData(
            readings: all.readings.filter { $0.timestamp < cutoff }, doses: all.boluses.filter { $0.timestamp < cutoff },
            meals: all.meals.filter { $0.timestamp < cutoff }, notes: [], settings: settings, now: cutoff, calendar: all.calendar
        )
        var outcome = Outcome()
        guard let adjustment = learnFood(history.food, in: known).proposal else { return outcome }
        outcome.proposed = true
        let effect = FoodEffect(foodName: "", carbFactor: adjustment.carbFactor, timeFactor: adjustment.timeFactor)
        for occasion in foodOccasions(history.food, in: all) where occasion.meal.timestamp > cutoff {
            let start = occasion.meal.timestamp
            for time in stride(from: 0.0, through: 180 * 60, by: 20 * 60).map(start.addingTimeInterval) {
                func made(_ effects: [UUID: FoodEffect]) -> Forecast? {
                    forecast(
                        readings: Array(readingsSlice(all.readings, in: time.addingTimeInterval(-3600)...time)),
                        doses: all.boluses(in: time.addingTimeInterval(-replayContext)...time), meals: all.meals(in: time.addingTimeInterval(-replayContext)...time),
                        therapy: settings.therapy, thresholds: settings.thresholds, sensorActivation: nil, now: time, foodEffects: effects
                    )
                }
                guard let plain = made([:]), let adjusted = made([occasion.meal.id: effect]) else { continue }
                for minutes in [30, 60, 120] {
                    let index = minutes / 5
                    guard let actual = actualGlucose(at: time.addingTimeInterval(Double(minutes) * 60), sortedReadings: all.readings) else { continue }
                    outcome.without.append(abs(plain.points[index].value - actual))
                    outcome.with.append(abs(adjusted.points[index].value - actual))
                    guard actual < settings.thresholds.low else { continue }
                    outcome.lows += 1
                    if plain.points[index].value >= settings.thresholds.low { outcome.missedWithout += 1 }
                    if adjusted.points[index].value >= settings.thresholds.low { outcome.missedWith += 1 }
                    if (adjusted.lowGuard?.points ?? adjusted.points)[index].value >= settings.thresholds.low { outcome.missedGuarded += 1 }
                }
            }
        }
        return outcome
    }
}
