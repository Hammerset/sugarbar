import Foundation

/// Why an occasion says little about the Food itself. It is still shown, but nothing is learned from it.
public enum OccasionIssue: String, Sendable, CaseIterable, Codable {
    case sharedMeal, otherMeal, earlierBolus, laterBolus, noBolus, sensorGap, offScale, unsteadyStart
    case notedEvent, excludedDay, otherFigures, tooRecent

    public var label: String {
        switch self {
        case .sharedMeal: "eaten with other foods"
        case .otherMeal: "another Meal close by"
        case .earlierBolus: "earlier Bolus still acting"
        case .laterBolus: "another Bolus within 2 h"
        case .noBolus: "no Bolus logged with it"
        case .sensorGap: "Readings missing"
        case .offScale: "sensor at LO or HI"
        case .unsteadyStart: "glucose already moving"
        case .notedEvent: "a note covers it"
        case .excludedDay: "day left out"
        case .otherFigures: "logged with other carb figures"
        case .tooRecent: "too recent, Doses may be missing"
        }
    }
}

public struct FoodResponseRules: Equatable, Sendable {
    public var lookback: TimeInterval = 180 * 86400
    /// Glucose is followed this long after the Meal, or until something else starts acting.
    public var window: TimeInterval = 4 * 3600
    /// Another Meal or a correction sooner than this makes the occasion unclean; later ones only end it early.
    public var minimumClean: TimeInterval = 2 * 3600
    /// A low ends an occasion (what follows is its treatment) but never makes it unclean:
    /// leaving lows out would teach that the Food raises glucose more than it does.
    public var minimumBeforeLow: TimeInterval = 45 * 60
    /// A Bolus this close to the Meal is the Meal's own.
    public var mealBolusLink: TimeInterval = 45 * 60
    public var maximumEarlierInsulin = 1.0
    public var maximumEarlierCarbs = 5.0
    public var minimumOtherCarbs = 5.0
    /// Carbs from which a Meal without any Bolus most likely has one missing.
    public var bolusExpectedFrom = 15.0
    public var maximumGap: TimeInterval = 20 * 60
    /// A larger change than this over the 30 minutes before the Meal, in mmol/L.
    public var maximumDriftBefore = 1.5
    /// Pen Doses reach History late.
    public var settleTime: TimeInterval = 12 * 3600

    public init() {}
    public static let `default` = FoodResponseRules()
}

/// How glucose went after one Meal of a Food. Worked out from History each time, never stored.
public struct FoodOccasion: Equatable, Sendable, Identifiable {
    public let meal: Meal
    public let food: MealFood
    public let baseline: Double?
    /// The highest glucose until `cleanUntil`, and when, in seconds after the Meal.
    public let peak: Double?
    public let timeToPeak: TimeInterval?
    /// Glucose 1, 2, 3 and 4 hours after the Meal, as far as `cleanUntil`.
    public let glucoseAtHour: [Int: Double]
    /// Glucose minus what the Forecast's insulin and carb model expected, at the same hours.
    public let differenceAtHour: [Int: Double]
    public let firstLow: Date?
    public let bolusUnits: Double
    /// Until when the response is this Meal's alone.
    public let cleanUntil: Date
    public let issues: [OccasionIssue]
    /// The user's notes about this Meal.
    public let remarks: [String]
    /// Glucose the model does not put down to insulin, every 15 minutes: what the carbs did.
    let samples: [CarbSample]

    public var id: UUID { meal.id }
    public var isClean: Bool { issues.isEmpty }
    public var rise: Double? { peak.flatMap { peak in baseline.map { peak - $0 } } }
}

struct CarbSample: Equatable, Sendable {
    let elapsed: TimeInterval
    /// Rise since the Meal with the modelled insulin effect taken out, mmol/L.
    let carbRise: Double
}

/// What the occasions are read from. Everything sorted by time.
public struct FoodResponseData: Sendable {
    public let readings: [Reading]
    public let boluses: [InsulinDose]
    public let meals: [Meal]
    public let notes: [ContextNote]
    public let settings: Settings
    public let now: Date
    public let calendar: Calendar

    public init(readings: [Reading], doses: [InsulinDose], meals: [Meal], notes: [ContextNote], settings: Settings, now: Date, calendar: Calendar = .current) {
        self.readings = readings.sorted { $0.timestamp < $1.timestamp }
        boluses = doses.filter { $0.kind == .bolus }.sorted { $0.timestamp < $1.timestamp }
        self.meals = meals.filter { $0.isEaten && $0.timestamp <= now }.sorted { $0.timestamp < $1.timestamp }
        self.notes = notes
        self.settings = settings
        self.now = now
        self.calendar = calendar
    }

    public init(history: HistoryStore, meals: [Meal], notes: [ContextNote], settings: Settings, now: Date, rules: FoodResponseRules = .default, calendar: Calendar = .current) {
        let span = now.addingTimeInterval(-rules.lookback - replayContext)...now
        self.init(
            readings: history.readings(in: span), doses: history.doses(in: span), meals: meals.filter { span.contains($0.timestamp) },
            notes: notes, settings: settings, now: now, calendar: calendar
        )
    }

    func boluses(in span: ClosedRange<Date>) -> [InsulinDose] {
        let start = boluses.partitioningIndex { $0.timestamp >= span.lowerBound }
        let end = boluses.partitioningIndex { $0.timestamp > span.upperBound }
        return Array(boluses[start..<max(start, end)])
    }

    func meals(in span: ClosedRange<Date>) -> [Meal] {
        let start = meals.partitioningIndex { $0.timestamp >= span.lowerBound }
        let end = meals.partitioningIndex { $0.timestamp > span.upperBound }
        return Array(meals[start..<max(start, end)])
    }
}

/// Every eaten Meal with `food` on it, newest first, and how glucose went.
public func foodOccasions(_ food: Food, in data: FoodResponseData, rules: FoodResponseRules = .default) -> [FoodOccasion] {
    data.meals.reversed().compactMap { meal in
        guard meal.timestamp >= data.now.addingTimeInterval(-rules.lookback),
              let logged = meal.foods?.first(where: { $0.foodId == food.id }) else { return nil }
        return foodOccasion(meal, logged: logged, food: food, in: data, rules: rules)
    }
}

private func foodOccasion(_ meal: Meal, logged: MealFood, food: Food, in data: FoodResponseData, rules: FoodResponseRules) -> FoodOccasion {
    let therapy = data.settings.therapy
    let thresholds = data.settings.thresholds
    let start = meal.timestamp
    var issues: Set<OccasionIssue> = []
    if meal.mainFood?.foodId != food.id { issues.insert(.sharedMeal) } else if !meal.matchesFigures(of: food) { issues.insert(.otherFigures) }

    var end = start.addingTimeInterval(rules.window)
    let others = data.meals(in: start.addingTimeInterval(-replayContext)...end).filter { $0.id != meal.id }
    let earlierCarbs = others.filter { $0.timestamp < start }.reduce(0) { $0 + $1.carbsGrams - $1.carbsAbsorbed(at: start, therapy: therapy) }
    if earlierCarbs > rules.maximumEarlierCarbs { issues.insert(.otherMeal) }
    if let next = others.first(where: { $0.timestamp >= start && $0.carbsGrams >= rules.minimumOtherCarbs }) {
        if next.timestamp < start.addingTimeInterval(rules.minimumClean) { issues.insert(.otherMeal) }
        end = min(end, next.timestamp)
    }

    let ownFrom = start.addingTimeInterval(-rules.mealBolusLink)
    let ownUntil = start.addingTimeInterval(rules.mealBolusLink)
    let boluses = data.boluses(in: start.addingTimeInterval(-therapy.insulinDuration)...end)
    let model = ExponentialInsulinModel(peak: therapy.insulinPeak, duration: therapy.insulinDuration)
    let earlierInsulin = boluses.filter { $0.timestamp < ownFrom }.reduce(0) { $0 + $1.units * model.remainingFraction(after: start.timeIntervalSince($1.timestamp)) }
    if earlierInsulin > rules.maximumEarlierInsulin { issues.insert(.earlierBolus) }
    if let later = boluses.first(where: { $0.timestamp > ownUntil }) {
        if later.timestamp < start.addingTimeInterval(rules.minimumClean) { issues.insert(.laterBolus) }
        end = min(end, later.timestamp)
    }
    let own = boluses.filter { $0.timestamp >= ownFrom && $0.timestamp <= ownUntil }.reduce(0) { $0 + $1.units }
    if own == 0, meal.carbsGrams >= rules.bolusExpectedFrom { issues.insert(.noBolus) }

    let baseline = actualGlucose(at: start, sortedReadings: data.readings)
    var after = Array(readingsSlice(data.readings, in: start...max(start, end)))
    let firstLow = after.first { $0.value < thresholds.low }?.timestamp
    if let firstLow {
        // A low within minutes of the Meal was on its way before it.
        if firstLow < start.addingTimeInterval(rules.minimumBeforeLow) { issues.insert(.unsteadyStart) }
        end = min(end, firstLow)
        after = after.filter { $0.timestamp <= end }
    }
    if after.contains(where: { $0.outOfRange == .high }) { issues.insert(.offScale) }
    if end > data.now { end = max(start, data.now) }
    let times = [start] + after.map(\.timestamp) + [end]
    if baseline == nil || after.isEmpty || zip(times, times.dropFirst()).contains(where: { $1.timeIntervalSince($0) > rules.maximumGap }) { issues.insert(.sensorGap) }
    if let baseline, let before = actualGlucose(at: start.addingTimeInterval(-1800), sortedReadings: data.readings), abs(baseline - before) > rules.maximumDriftBefore {
        issues.insert(.unsteadyStart)
    }
    if start.addingTimeInterval(rules.window + rules.settleTime) > data.now { issues.insert(.tooRecent) }

    let remarks = data.notes.filter { $0.mealId == meal.id }
    let span = start...max(start, end)
    if remarks.contains(where: \.leavesOutMeals) || data.notes.contains(where: { $0.mayAffect(span, now: data.now) }) { issues.insert(.notedEvent) }
    let excludedDays = Set(data.settings.therapyLearning.excludedDays.map(\.day))
    if excludedDays.contains(dayKey(start, calendar: data.calendar)) { issues.insert(.excludedDay) }

    var samples: [CarbSample] = []
    var glucoseAtHour: [Int: Double] = [:]
    var differenceAtHour: [Int: Double] = [:]
    if let baseline {
        let hours = Dictionary(uniqueKeysWithValues: (1...4).map { ($0 * 60, $0) })
        for minute in stride(from: 15, through: Int(rules.window / 60), by: 15) {
            let date = start.addingTimeInterval(Double(minute) * 60)
            guard date <= end, let actual = actualGlucose(at: date, sortedReadings: data.readings) else { continue }
            let hour = hours[minute]
            if let hour { glucoseAtHour[hour] = actual }
            guard let sensitivity = therapy.insulinSensitivity, let ratio = therapy.carbRatio else { continue }
            let insulin = boluses.filter { $0.timestamp <= date }.reduce(0) { total, dose in
                let acted = model.remainingFraction(after: start.timeIntervalSince(dose.timestamp)) - model.remainingFraction(after: date.timeIntervalSince(dose.timestamp))
                return total + dose.units * sensitivity * acted
            }
            let sample = CarbSample(elapsed: Double(minute) * 60, carbRise: actual - baseline + insulin)
            samples.append(sample)
            if let hour { differenceAtHour[hour] = sample.carbRise - meal.carbsAbsorbed(at: date, therapy: therapy) * sensitivity / ratio }
        }
    }
    let highest = after.max { $0.value < $1.value }
    return FoodOccasion(
        meal: meal, food: logged, baseline: baseline,
        peak: highest?.value, timeToPeak: highest?.timestamp.timeIntervalSince(start),
        glucoseAtHour: glucoseAtHour, differenceAtHour: differenceAtHour,
        firstLow: firstLow, bolusUnits: own, cleanUntil: end,
        issues: OccasionIssue.allCases.filter(issues.contains),
        remarks: remarks.map(\.text), samples: samples
    )
}

/// The middle of the clean occasions, with how many there were.
public struct FoodResponseSummary: Equatable, Sendable {
    public let occasions: Int
    public let clean: Int
    public let lows: Int
    public let rise: Double?
    public let riseRange: ClosedRange<Double>?
    public let timeToPeak: TimeInterval?
    public let differenceAtHour: [Int: Double]

    public init(_ occasions: [FoodOccasion]) {
        let clean = occasions.filter(\.isClean)
        self.occasions = occasions.count
        self.clean = clean.count
        lows = clean.filter { $0.firstLow != nil }.count
        let rises = clean.compactMap(\.rise)
        rise = median(rises)
        riseRange = rises.min().flatMap { low in rises.max().map { low...$0 } }
        timeToPeak = median(clean.compactMap(\.timeToPeak))
        differenceAtHour = Dictionary(uniqueKeysWithValues: (1...4).compactMap { hour in
            let values = clean.compactMap { $0.differenceAtHour[hour] }
            // An hour most occasions did not reach would compare different Meals.
            return values.count * 2 > clean.count ? median(values).map { (hour, $0) } : nil
        })
    }

    /// "3 clean of 5 occasions: usually +4.1 mmol/L (3.2 to 5.0), peak after 55 min; 1 went low".
    public var line: String {
        guard occasions > 0 else { return "Not eaten yet since it was saved." }
        guard clean > 0, let rise, let riseRange, let timeToPeak else {
            return "\(occasions) \(occasions == 1 ? "occasion" : "occasions"), none clean enough to compare."
        }
        var text = "\(clean) clean of \(occasions) \(occasions == 1 ? "occasion" : "occasions"): "
        text += clean == 1
            ? "\(signed(rise)) mmol/L, peak after \(Int(timeToPeak / 60)) min"
            : "usually \(signed(rise)) mmol/L (\(signed(riseRange.lowerBound)) to \(signed(riseRange.upperBound))), peak after \(Int(timeToPeak / 60)) min"
        if let hour = [3, 2, 4, 1].first(where: { differenceAtHour[$0] != nil }), let difference = differenceAtHour[hour] {
            text += "; at \(hour) h \(signed(difference)) against the Forecast's model"
        }
        if lows > 0 { text += "; \(lows) went low" }
        return text + "."
    }
}

func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
}
