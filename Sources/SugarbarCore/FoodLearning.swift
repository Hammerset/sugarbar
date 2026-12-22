import Foundation

/// How a Food's carbs act compared with the Therapy Settings' carb model, approved by the user for the Forecast.
/// It belongs to the settings and absorption speed it was learned with and does nothing once either changes.
public struct FoodAdjustment: Codable, Equatable, Sendable {
    /// The Food acts like this many times its logged carbs.
    public let carbFactor: Double
    /// Its carbs take this many times the usual absorption time.
    public let timeFactor: Double
    public let absorption: CarbAbsorption
    public let basis: FoodAdjustmentBasis
    public let occasions: Int
    public let backtest: FoodBacktest
    public let learnedAt: Date

    public static let carbFactorRange = 0.75...1.25
    public static let timeFactorRange = 0.7...1.4

    public init(carbFactor: Double, timeFactor: Double, absorption: CarbAbsorption, basis: FoodAdjustmentBasis, occasions: Int, backtest: FoodBacktest, learnedAt: Date) {
        self.carbFactor = Self.bounded(carbFactor, Self.carbFactorRange)
        self.timeFactor = Self.bounded(timeFactor, Self.timeFactorRange)
        self.absorption = absorption
        self.basis = basis
        self.occasions = occasions
        self.backtest = backtest
        self.learnedAt = learnedAt
    }

    /// Bounded on the way in too, whatever wrote the record.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            carbFactor: try container.decode(Double.self, forKey: .carbFactor),
            timeFactor: try container.decode(Double.self, forKey: .timeFactor),
            absorption: try container.decode(CarbAbsorption.self, forKey: .absorption),
            basis: try container.decode(FoodAdjustmentBasis.self, forKey: .basis),
            occasions: try container.decode(Int.self, forKey: .occasions),
            backtest: try container.decode(FoodBacktest.self, forKey: .backtest),
            learnedAt: try container.decode(Date.self, forKey: .learnedAt)
        )
    }

    private static func bounded(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : 1
    }

    /// "acts like 1.15× its carbs, absorbing 1.2× as slowly".
    public var effect: String { foodEffectText(carbFactor: carbFactor, timeFactor: timeFactor) }

    public var evidence: String { "from \(occasions) clean occasions; \(backtest.line)" }
}

func foodEffectText(carbFactor: Double, timeFactor: Double) -> String {
    var parts: [String] = []
    if carbFactor != 1 { parts.append("acts like \(formatFactor(carbFactor))× its carbs") }
    if timeFactor != 1 { parts.append("takes \(formatFactor(timeFactor))× as long to absorb") }
    return parts.isEmpty ? "acts as logged" : parts.joined(separator: " and ")
}

/// The Therapy Settings and the Food's own carb figure an adjustment is relative to.
public struct FoodAdjustmentBasis: Codable, Equatable, Sendable {
    public let insulinSensitivity: Double
    public let carbRatio: Double
    public let insulinPeak: TimeInterval
    public let insulinDuration: TimeInterval
    public let absorptionTime: TimeInterval
    /// The Food's carbs per portion or 100 g; nil when they were unknown.
    public let foodCarbs: Double?
    public let foodBasis: FoodBasis

    public init?(_ therapy: TherapySettings, absorption: CarbAbsorption, food: Food) {
        guard therapy.isValid, let sensitivity = therapy.insulinSensitivity, let ratio = therapy.carbRatio else { return nil }
        insulinSensitivity = sensitivity
        carbRatio = ratio
        insulinPeak = therapy.insulinPeak
        insulinDuration = therapy.insulinDuration
        absorptionTime = therapy.absorptionTime(absorption)
        foodCarbs = food.nutrients.carbsGrams
        foodBasis = food.basis
    }
}

/// The Forecast with and without the adjustment on occasions it had not seen, each judged by an
/// adjustment learned only from the occasions before it.
public struct FoodBacktest: Codable, Equatable, Sendable {
    public let occasions: Int
    /// Mean absolute error 30, 60 and 120 minutes ahead, mmol/L.
    public let errorWithout: Double
    public let errorWith: Double
    public let improved: Int
    /// Forecasts made in the 2 hours before a low that did not show one by then.
    public let missedLowsWithout: Int
    public let missedLowsWith: Int

    public init(occasions: Int, errorWithout: Double, errorWith: Double, improved: Int, missedLowsWithout: Int, missedLowsWith: Int) {
        self.occasions = occasions
        self.errorWithout = errorWithout
        self.errorWith = errorWith
        self.improved = improved
        self.missedLowsWithout = missedLowsWithout
        self.missedLowsWith = missedLowsWith
    }

    public var line: String {
        "on \(occasions) later \(occasions == 1 ? "occasion" : "occasions") the Forecast was off by ±\(String(format: "%.2f", errorWith)) with it and ±\(String(format: "%.2f", errorWithout)) mmol/L without, better on \(improved), lows not shown \(missedLowsWith) against \(missedLowsWithout)"
    }
}

/// Whether approved Food Adjustments change the Forecast. Off until the user turns it on.
public struct FoodForecastSettings: Codable, Equatable, Sendable {
    public var isEnabled: Bool

    public init(isEnabled: Bool = false) { self.isEnabled = isEnabled }

    public static let `default` = FoodForecastSettings()
}

/// What a Food Adjustment does to one Meal in the Forecast.
public struct FoodEffect: Equatable, Sendable {
    public let foodName: String
    public let carbFactor: Double
    public let timeFactor: Double

    public init(foodName: String, carbFactor: Double, timeFactor: Double) {
        self.foodName = foodName
        self.carbFactor = carbFactor
        self.timeFactor = timeFactor
    }

    /// "acts like 1.15× its carbs".
    public var effect: String { foodEffectText(carbFactor: carbFactor, timeFactor: timeFactor) }

    public var text: String { "\(foodName) \(effect)" }

    /// `text` for Claude, with the Food's name marked as the user's own text.
    var quoted: String { "\(quotedText(foodName, limit: Food.maximumNameLength)) \(effect)" }
}

public enum FoodAdjustmentPause: Equatable, Sendable {
    case turnedOff, settingsChanged, figuresChanged

    public var message: String {
        switch self {
        case .turnedOff: "Not used: food responses are turned off for the Forecast."
        case .settingsChanged: "Not used: your Therapy Settings changed since it was learned."
        case .figuresChanged: "Not used: this food's carb figure changed since it was learned."
        }
    }
}

public extension Food {
    /// Why the approved adjustment does nothing right now; nil when it applies (or there is none).
    func adjustmentPause(_ settings: Settings) -> FoodAdjustmentPause? {
        guard let adjustment else { return nil }
        if adjustment.basis.foodCarbs != nutrients.carbsGrams || adjustment.basis.foodBasis != basis { return .figuresChanged }
        if FoodAdjustmentBasis(settings.therapy, absorption: adjustment.absorption, food: self) != adjustment.basis { return .settingsChanged }
        return settings.foodForecast.isEnabled ? nil : .turnedOff
    }

    /// The approved adjustment for a Meal logged with this Food as it is now and the absorption it was learned with.
    func effect(on meal: Meal, settings: Settings) -> FoodEffect? {
        guard let adjustment, adjustmentPause(settings) == nil, meal.carbAbsorption == adjustment.absorption, meal.matchesFigures(of: self) else { return nil }
        return FoodEffect(foodName: name, carbFactor: adjustment.carbFactor, timeFactor: adjustment.timeFactor)
    }
}

/// The approved Food Adjustments that apply to `meals`, by Meal.
public func foodEffects(_ meals: [Meal], foods: [Food], settings: Settings) -> [UUID: FoodEffect] {
    guard settings.foodForecast.isEnabled else { return [:] }
    let byId = Dictionary(foods.map { ($0.id, $0) }) { $1 }
    return Dictionary(meals.compactMap { meal in
        meal.mainFood.flatMap { byId[$0.foodId]?.effect(on: meal, settings: settings) }.map { (meal.id, $0) }
    }) { $1 }
}

public struct FoodLearningOptions: Equatable, Sendable {
    public var minimumOccasions = 8
    public var minimumDays = 4
    /// The backtest starts once this many occasions came before.
    public var minimumTraining = 4
    /// The pull towards the settings as they are: with n occasions the deviation counts n / (n + this).
    public var shrinkage = 4.0
    /// Explanations whose error is within this share of each other count as equally good.
    public var fitTolerance = 0.05
    /// A low counts as shown when the Forecast reaches one no later than this after it began.
    public var lowTolerance: TimeInterval = 15 * 60
    public var lowHorizon: TimeInterval = 2 * 3600
    public var minimumImprovement = 0.05
    public var minimumAbsoluteImprovement = 0.1
    public var minimumImprovedShare = 0.6
    public var spacing: TimeInterval = 10 * 60
    public var horizons = [30, 60, 120]

    public init() {}
    public static let `default` = FoodLearningOptions()
}

public enum FoodVerdict: Equatable, Sendable {
    case needsTherapySettings
    case notEnough(clean: Int, needed: Int)
    case asExpected
    case notBetter(FoodBacktest)
    case proposed(FoodAdjustment)

    public var message: String {
        switch self {
        case .needsTherapySettings: "Needs your carb ratio and insulin sensitivity to compare with."
        case let .notEnough(clean, needed): "\(clean) of \(needed) clean occasions, on at least \(FoodLearningOptions.default.minimumDays) days, needed before anything is proposed for the Forecast."
        case .asExpected: "Acts about as the Forecast already expects."
        case let .notBetter(backtest): "No adjustment: it would not clearly help. Tried \(backtest.line)."
        case let .proposed(adjustment): "This food \(adjustment.effect), \(adjustment.evidence)."
        }
    }
}

public struct FoodLearning: Equatable, Sendable {
    public let foodId: UUID
    public let occasions: [FoodOccasion]
    public let summary: FoodResponseSummary
    public let verdict: FoodVerdict

    public var proposal: FoodAdjustment? {
        if case let .proposed(adjustment) = verdict { return adjustment }
        return nil
    }
}

struct FoodFit: Equatable {
    var carbFactor: Double
    var timeFactor: Double
}

/// What the clean occasions say about `food`, and whether an adjustment earns a place in the Forecast.
public func learnFood(_ food: Food, in data: FoodResponseData, rules: FoodResponseRules = .default, options: FoodLearningOptions = .default) -> FoodLearning {
    let occasions = foodOccasions(food, in: data, rules: rules)
    return FoodLearning(
        foodId: food.id, occasions: occasions, summary: FoodResponseSummary(occasions),
        verdict: foodVerdict(occasions, food: food, data: data, rules: rules, options: options)
    )
}

public func learnFoods(_ foods: [Food], in data: FoodResponseData) -> [UUID: FoodLearning] {
    Dictionary(concurrentMap(foods) { ($0.id, learnFood($0, in: data)) }) { $1 }
}

private func foodVerdict(_ occasions: [FoodOccasion], food: Food, data: FoodResponseData, rules: FoodResponseRules, options: FoodLearningOptions) -> FoodVerdict {
    let clean = occasions.filter { $0.isClean && !$0.samples.isEmpty }
    let speeds = Dictionary(grouping: clean) { $0.meal.carbAbsorption }
    let speed = CarbAbsorption.allCases.max { (speeds[$0]?.count ?? 0) < (speeds[$1]?.count ?? 0) } ?? .normal
    guard let basis = FoodAdjustmentBasis(data.settings.therapy, absorption: speed, food: food) else { return .needsTherapySettings }
    let used = (speeds[speed] ?? []).sorted { $0.meal.timestamp < $1.meal.timestamp }
    let days = Set(used.map { dayKey($0.meal.timestamp, calendar: data.calendar) }).count
    guard used.count >= options.minimumOccasions, days >= options.minimumDays else {
        return .notEnough(clean: used.count, needed: options.minimumOccasions)
    }
    guard let fit = fitFood(used, therapy: data.settings.therapy, options: options) else { return .asExpected }
    guard let backtest = backtestFood(used, data: data, rules: rules, options: options) else {
        return .notEnough(clean: used.count, needed: used.count + 1)
    }
    let gain = backtest.errorWithout - backtest.errorWith
    guard gain >= options.minimumAbsoluteImprovement, gain >= options.minimumImprovement * backtest.errorWithout,
          Double(backtest.improved) >= options.minimumImprovedShare * Double(backtest.occasions),
          backtest.missedLowsWith <= backtest.missedLowsWithout
    else { return .notBetter(backtest) }
    return .proposed(FoodAdjustment(
        carbFactor: fit.carbFactor, timeFactor: fit.timeFactor, absorption: speed, basis: basis,
        occasions: used.count, backtest: backtest, learnedAt: data.now
    ))
}

/// The size or speed that explains the occasions best, each occasion counting the same, pulled towards
/// 1 for few occasions, bounded, and in steps of 0.05. Nil when that leaves nothing to adjust.
/// An occasion that ended in a low shows only how fast glucose moved, and then fewer carbs and slower
/// carbs look the same: of explanations about as good, the one with the fewest carbs is taken, so the
/// Forecast does not count on carbs that may never come. Both change only if that is clearly better.
func fitFood(_ occasions: [FoodOccasion], therapy: TherapySettings, options: FoodLearningOptions = .default) -> FoodFit? {
    guard let sensitivity = therapy.insulinSensitivity, let ratio = therapy.carbRatio, !occasions.isEmpty else { return nil }
    func error(_ fit: FoodFit) -> Double {
        occasions.reduce(0) { total, occasion in
            let full = occasion.meal.carbsGrams * sensitivity / ratio * fit.carbFactor
            let time = occasion.meal.absorptionTime(therapy) * fit.timeFactor
            let misses = occasion.samples.map { abs($0.carbRise - full * min($0.elapsed / time, 1)) }
            return total + misses.reduce(0, +) / Double(max(1, misses.count))
        }
    }
    let sizes = (10...30).map { Double($0) / 20 }
    let times = (5...20).map { Double($0) / 10 }
    func best(_ fits: [FoodFit]) -> (fit: FoodFit, error: Double) {
        fits.map { ($0, error($0)) }.min { $0.1 < $1.1 }!
    }
    let asLogged = FoodFit(carbFactor: 1, timeFactor: 1)
    let single = [best(sizes.map { FoodFit(carbFactor: $0, timeFactor: 1) }), best(times.map { FoodFit(carbFactor: 1, timeFactor: $0) })]
    let both = best(sizes.flatMap { size in times.map { FoodFit(carbFactor: size, timeFactor: $0) } })
    func isAboutAsGood(_ value: Double, as other: Double) -> Bool { value <= other * (1 + options.fitTolerance) + 0.01 }
    let best: FoodFit
    if isAboutAsGood(error(asLogged), as: both.error) {
        return nil
    } else if let chosen = single.filter({ isAboutAsGood($0.error, as: both.error) }).min(by: { $0.fit.carbFactor < $1.fit.carbFactor }) {
        best = chosen.fit
    } else {
        best = both.fit
    }
    let weight = Double(occasions.count) / (Double(occasions.count) + options.shrinkage)
    func settled(_ raw: Double, _ range: ClosedRange<Double>) -> Double {
        let value = min(max(1 + (raw - 1) * weight, range.lowerBound), range.upperBound)
        return (value * 20).rounded() / 20
    }
    let fit = FoodFit(
        carbFactor: settled(best.carbFactor, FoodAdjustment.carbFactorRange),
        timeFactor: settled(best.timeFactor, FoodAdjustment.timeFactorRange)
    )
    return fit == FoodFit(carbFactor: 1, timeFactor: 1) ? nil : fit
}

/// Walks forward through the occasions: each is forecast with an adjustment fitted only to those over
/// before it began, from only the Readings, Doses and Meals known at each moment.
func backtestFood(_ occasions: [FoodOccasion], data: FoodResponseData, rules: FoodResponseRules, options: FoodLearningOptions) -> FoodBacktest? {
    let therapy = data.settings.therapy
    let low = data.settings.thresholds.low
    var without: [Double] = []
    var with: [Double] = []
    var missedWithout = 0
    var missedWith = 0
    for occasion in occasions {
        let start = occasion.meal.timestamp
        let earlier = occasions.filter { $0.meal.timestamp.addingTimeInterval(rules.window + rules.settleTime) <= start }
        guard earlier.count >= options.minimumTraining else { continue }
        let fit = fitFood(earlier, therapy: therapy, options: options)
        let effects = fit.map { [occasion.meal.id: FoodEffect(foodName: "", carbFactor: $0.carbFactor, timeFactor: $0.timeFactor)] } ?? [:]
        var errors: [(Double, Double)] = []
        for time in replayTimes(Array(readingsSlice(data.readings, in: start...occasion.cleanUntil)), in: start...occasion.cleanUntil, spacing: options.spacing) {
            let since = time.addingTimeInterval(-replayContext)
            func made(_ effects: [UUID: FoodEffect]) -> [ForecastPoint]? {
                forecast(
                    readings: Array(readingsSlice(data.readings, in: time.addingTimeInterval(-4 * momentumWindow)...time)),
                    doses: data.boluses(in: since...time), meals: data.meals(in: since...time),
                    therapy: therapy, thresholds: data.settings.thresholds, sensorActivation: nil, now: time, foodEffects: effects
                )?.points
            }
            guard let plain = made([:]), let adjusted = effects.isEmpty ? plain : made(effects) else { continue }
            if let firstLow = occasion.firstLow, time < firstLow, firstLow.timeIntervalSince(time) <= options.lowHorizon {
                func shows(_ points: [ForecastPoint]) -> Bool {
                    points.contains { $0.value < low && $0.date <= firstLow.addingTimeInterval(options.lowTolerance) }
                }
                if !shows(plain) { missedWithout += 1 }
                if !shows(adjusted) { missedWith += 1 }
            }
            for minutes in options.horizons {
                let index = Int(Double(minutes) * 60 / forecastStep)
                let target = time.addingTimeInterval(Double(minutes) * 60)
                guard target <= occasion.cleanUntil, index < plain.count, index < adjusted.count,
                      let actual = actualGlucose(at: target, sortedReadings: data.readings) else { continue }
                errors.append((abs(plain[index].value - actual), abs(adjusted[index].value - actual)))
            }
        }
        guard !errors.isEmpty else { continue }
        without.append(errors.map(\.0).reduce(0, +) / Double(errors.count))
        with.append(errors.map(\.1).reduce(0, +) / Double(errors.count))
    }
    guard !with.isEmpty else { return nil }
    return FoodBacktest(
        occasions: with.count,
        errorWithout: without.reduce(0, +) / Double(without.count),
        errorWith: with.reduce(0, +) / Double(with.count),
        improved: zip(without, with).filter { $1 < $0 - 0.005 }.count,
        missedLowsWithout: missedWithout,
        missedLowsWith: missedWith
    )
}
