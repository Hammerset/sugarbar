import Foundation

/// How long the Sync Server waits for Claude.
public let claudeReviewTimeout: TimeInterval = 90
/// A Claude Review is dropped this long after it was asked for.
public let claudeReviewLifetime: TimeInterval = 30 * 60
/// How far a review may move the effect of insulin; 1 is as in Therapy Settings.
public let claudeReviewInsulinRange: ClosedRange<Double> = 0.7...1.3
public let claudeReviewContextLimit = 24_000
public let claudeReviewMealLimit = 8

/// What a device sends the Sync Server for a Claude Review. The server puts its own instructions
/// around `context` and lets Claude change nothing but the speed of `meals` and the effect of insulin.
public struct ClaudeReviewRequest: Codable, Equatable, Sendable {
    public struct ReviewableMeal: Codable, Equatable, Sendable {
        /// "M1", which stands for the Meal in `context`; its real id stays on the device.
        public let label: String
        public let speed: CarbAbsorption

        public init(label: String, speed: CarbAbsorption) {
            self.label = label
            self.speed = speed
        }
    }

    public let context: String
    public let meals: [ReviewableMeal]

    public init(context: String, meals: [ReviewableMeal]) {
        self.context = context
        self.meals = meals
    }
}

/// Claude's bounded answer: changes to what goes into the Forecast, never glucose values.
public struct ClaudeReviewAnswer: Codable, Equatable, Sendable {
    public struct InsulinEffect: Codable, Equatable, Sendable {
        /// 0.8 means a unit lowers glucose by 80% of the insulin sensitivity.
        public var factor: Double
        public var reason: String
        public var evidence: String

        public init(factor: Double, reason: String, evidence: String) {
            self.factor = factor
            self.reason = reason
            self.evidence = evidence
        }
    }

    public struct MealSpeed: Codable, Equatable, Sendable {
        public var meal: String
        public var speed: CarbAbsorption
        public var reason: String
        public var evidence: String

        public init(meal: String, speed: CarbAbsorption, reason: String, evidence: String) {
            self.meal = meal
            self.speed = speed
            self.reason = reason
            self.evidence = evidence
        }
    }

    public var summary: String
    public var insulinEffect: InsulinEffect?
    public var meals: [MealSpeed]
    /// The model that answered.
    public var model: String?

    public init(summary: String, insulinEffect: InsulinEffect? = nil, meals: [MealSpeed] = [], model: String? = nil) {
        self.summary = summary
        self.insulinEffect = insulinEffect
        self.meals = meals
        self.model = model
    }

    public var changesNothing: Bool { insulinEffect == nil && meals.isEmpty }

    /// Only what a review may do: known Meals, each once and to another speed, the insulin effect within
    /// `claudeReviewInsulinRange`, and every change with a reason. Run on the server and again on the device.
    public func checked(for request: ClaudeReviewRequest) -> ClaudeReviewAnswer {
        func plain(_ text: String, _ limit: Int) -> String {
            let flat = text.components(separatedBy: CharacterSet.newlines.union(.controlCharacters)).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
        }
        var checked = ClaudeReviewAnswer(summary: plain(summary, 400), model: model.map { plain($0, 60) })
        if var insulin = insulinEffect, insulin.factor.isFinite {
            let range = claudeReviewInsulinRange
            insulin.factor = min(max(insulin.factor, range.lowerBound), range.upperBound)
            insulin.reason = plain(insulin.reason, 300)
            insulin.evidence = plain(insulin.evidence, 300)
            if abs(insulin.factor - 1) >= 0.01, !insulin.reason.isEmpty { checked.insulinEffect = insulin }
        }
        let speeds = Dictionary(request.meals.map { ($0.label, $0.speed) }) { first, _ in first }
        var seen: Set<String> = []
        for var change in meals {
            change.reason = plain(change.reason, 300)
            change.evidence = plain(change.evidence, 300)
            guard let current = speeds[change.meal], current != change.speed, !change.reason.isEmpty,
                  seen.insert(change.meal).inserted else { continue }
            checked.meals.append(change)
        }
        return checked
    }
}

/// Everything the Forecast is made from besides Readings. A review holds only while this stays the same.
struct ClaudeReviewBasis: Equatable, Sendable {
    let since: Date
    let doses: [InsulinDose]
    let meals: [Meal]
    let therapy: TherapySettings
    let thresholds: Thresholds

    init(since: Date, history: HistoryStore, meals: [Meal], settings: Settings, now: Date) {
        self.since = since
        doses = history.doses(in: since...max(now, since)).sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
        self.meals = meals.filter { $0.timestamp >= since }.sorted { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }
        therapy = settings.therapy
        thresholds = settings.thresholds
    }
}

/// A question to Claude: what is sent, and what the device needs to use the answer.
public struct ClaudeReviewQuestion: Sendable {
    public let request: ClaudeReviewRequest
    let mealIds: [String: UUID]
    let basis: ClaudeReviewBasis
    let askedAt: Date
}

/// Claude's answer, held in memory on the device that asked. It draws a second curve beside the default
/// Forecast and is never saved into Meals, Therapy Settings or the Suggested Dose.
public struct ClaudeReview: Equatable, Sendable {
    public struct MealChange: Equatable, Sendable, Identifiable {
        public let id: UUID
        public let name: String
        public let from: CarbAbsorption
        public let to: CarbAbsorption
        public let reason: String
        public let evidence: String
    }

    public let askedAt: Date
    public let summary: String
    public let insulinEffect: ClaudeReviewAnswer.InsulinEffect?
    public let mealChanges: [MealChange]
    public let model: String?
    let basis: ClaudeReviewBasis

    public init(_ answer: ClaudeReviewAnswer, to question: ClaudeReviewQuestion) {
        let answer = answer.checked(for: question.request)
        askedAt = question.askedAt
        basis = question.basis
        summary = answer.summary
        model = answer.model
        insulinEffect = answer.insulinEffect.flatMap { effect in
            question.basis.therapy.scalingInsulin(by: effect.factor).isValid ? effect : nil
        }
        mealChanges = answer.meals.compactMap { change in
            guard let id = question.mealIds[change.meal], let meal = question.basis.meals.first(where: { $0.id == id }) else { return nil }
            let name = meal.summary.isEmpty ? "\(formatGrams(meal.carbsGrams)) g" : meal.summary
            return MealChange(id: id, name: name, from: meal.carbAbsorption, to: change.speed, reason: change.reason, evidence: change.evidence)
        }
    }

    public var changesNothing: Bool { insulinEffect == nil && mealChanges.isEmpty }

    /// False once a Dose, a Meal, Therapy Settings or the Reference Range changed, or it got too old.
    public func isCurrent(history: HistoryStore, meals: [Meal], settings: Settings, now: Date) -> Bool {
        now.timeIntervalSince(askedAt) < claudeReviewLifetime
            && basis == ClaudeReviewBasis(since: basis.since, history: history, meals: meals, settings: settings, now: now)
    }

    /// The app's own Forecast with the review's changes to its inputs. Nil whenever there is no Forecast.
    public func forecast(history: HistoryStore, meals: [Meal], sensorActivation: Date?, settings: Settings, now: Date) -> Forecast? {
        var settings = settings
        if let insulinEffect { settings.therapy = settings.therapy.scalingInsulin(by: insulinEffect.factor) }
        let speeds = Dictionary(mealChanges.map { ($0.id, $0.to) }) { $1 }
        return forecastFromHistory(
            history,
            meals: meals.map { meal in speeds[meal.id].map { meal.with(carbAbsorption: $0) } ?? meal },
            sensorActivation: sensorActivation,
            settings: settings,
            now: now
        )
    }
}

extension TherapySettings {
    /// Insulin acting `factor` as strongly. The carb ratio moves along so a gram of carbs still raises glucose as much.
    func scalingInsulin(by factor: Double) -> TherapySettings {
        var scaled = self
        scaled.insulinSensitivity = insulinSensitivity.map { $0 * factor }
        scaled.carbRatio = carbRatio.map { $0 * factor }
        return scaled
    }
}

/// Why no review can be asked for now; nil when one can.
public func claudeReviewObstacle(latest: Reading?, sensorActivation: Date?, forecast: Forecast?, therapy: TherapySettings, now: Date) -> String? {
    if !therapy.isComplete { return "Enter Therapy Settings first." }
    guard let latest, !latest.isStale(at: now) else { return "There is no recent Reading to forecast from." }
    if warmUpRemaining(activatedAt: sensorActivation, now: now) != nil { return "The sensor is still warming up." }
    if latest.outOfRange != nil { return "Glucose is outside what the sensor can measure." }
    return forecast == nil ? "There is no Forecast to review now." : nil
}

/// Gathers what matters for the next hours. No name, account or record id is included.
public func claudeReviewQuestion(
    history: HistoryStore,
    meals: [Meal],
    forecast: Forecast,
    settings: Settings,
    foods: [Food],
    foodLearning: [UUID: FoodLearning],
    notes: [ContextNote],
    now: Date,
    timeZone: TimeZone = .current
) -> ClaudeReviewQuestion {
    let therapy = settings.therapy
    let since = now.addingTimeInterval(-max(therapy.insulinDuration, therapy.slowCarbAbsorptionTime))
    let basis = ClaudeReviewBasis(since: since, history: history, meals: meals, settings: settings, now: now)
    let clock = DateFormatter()
    clock.locale = Locale(identifier: "en_US_POSIX")
    clock.timeZone = timeZone
    clock.dateFormat = "EEE HH:mm"
    func when(_ date: Date) -> String {
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded())
        return "\(clock.string(from: date)) (\(minutes <= 0 ? "\(-minutes) min ago" : "in \(minutes) min"))"
    }

    let acting = Array(basis.meals.filter { meal in
        meal.carbsGrams > 0 && meal.timestamp <= now.addingTimeInterval(forecastDisplayHorizon)
            && (meal.isEaten || meal.timestamp > now.addingTimeInterval(-mealPlanLifetime))
    }.suffix(claudeReviewMealLimit))
    let labelled = acting.enumerated().map { ("M\($0.offset + 1)", $0.element) }

    var lines = ["Now: \(clock.string(from: now)). Glucose in mmol/L."]
    if let sensitivity = therapy.insulinSensitivity, let ratio = therapy.carbRatio {
        lines.append("Therapy settings: 1 u lowers glucose \(formatTherapyNumber(sensitivity)); 1 u covers \(formatTherapyNumber(ratio)) g carbs; insulin acts \(formatOneDecimal(therapy.insulinDuration / 3600)) h, peak at \(Int(therapy.insulinPeak / 60)) min; carbs absorb in \(Int(therapy.fastCarbAbsorptionTime / 60)) (fast), \(Int(therapy.carbAbsorptionTime / 60)) (normal) or \(Int(therapy.slowCarbAbsorptionTime / 60)) min (slow). Reference range \(formatMmolPerL(settings.thresholds.low))-\(formatMmolPerL(settings.thresholds.high)).")
    }

    var last: Date?
    let readings = history.readings(in: now.addingTimeInterval(-3 * 3600)...now).sorted { $0.timestamp > $1.timestamp }.filter { reading in
        if let last, last.timeIntervalSince(reading.timestamp) < 9.5 * 60 { return false }
        last = reading.timestamp
        return true
    }
    lines.append("Readings, minutes before now: " + readings.reversed().map {
        "\(Int((now.timeIntervalSince($0.timestamp) / 60).rounded())): \(formatMmolPerL($0.value))"
    }.joined(separator: ", "))

    let doses = history.doses(in: now.addingTimeInterval(-36 * 3600)...now)
        .filter { $0.kind == .basal || $0.timestamp >= since }
        .sorted { $0.timestamp < $1.timestamp }
    lines.append(doses.isEmpty ? "Insulin: none logged." : "Insulin:")
    lines += doses.map { "- \($0.kind == .bolus ? "bolus" : "basal") \(formatUnits($0.units)) u, \(when($0.timestamp))" }

    lines.append(labelled.isEmpty ? "Meals: none acting." : "Meals:")
    for (label, meal) in labelled {
        var line = "- \(label): \(formatGrams(meal.carbsGrams)) g carbs, set to \(meal.carbAbsorption.rawValue), \(meal.isPlanned && meal.timestamp > now ? "planned " : "")\(when(meal.timestamp))"
        if let macros = macroLine(fat: meal.fatGrams, protein: meal.proteinGrams, energy: meal.energyKcal, fibre: meal.fibreGrams) { line += "; \(macros)" }
        if !meal.summary.isEmpty { line += "; \(quotedText(meal.summary, limit: 120))" }
        if let eaten = meal.foods, !eaten.isEmpty { line += "; foods: \(mealFoodsLine(eaten))" }
        lines.append(line)
    }

    let start = forecast.points.first?.date ?? now
    let curve = forecast.displayPoints.filter { Int(($0.date.timeIntervalSince(start) / 60).rounded()) % 30 == 0 }
    lines.append("Default forecast, minutes after the latest Reading: " + curve.map {
        "\(Int(($0.date.timeIntervalSince(start) / 60).rounded())): \(formatMmolPerL($0.value))"
    }.joined(separator: ", "))
    lines.append("On board: \(formatUnits(forecast.insulinOnBoard)) u, \(formatGrams(forecast.carbsOnBoard)) g carbs. The forecast already runs the remaining carbs at \(String(format: "%.2f", forecast.carbAbsorptionFactor)) of their set speed after comparing the last 30 minutes with the model"
        + (forecast.unexplainedRate.map { ", and already carries on a trend of \(String(format: "%+.3f", $0)) per minute that insulin and carbs do not explain" } ?? "") + ".")
    if let personal = personalContextLines(
        notes: notes, foods: foods, learning: foodLearning, meals: acting,
        span: now.addingTimeInterval(-48 * 3600)...now.addingTimeInterval(forecastDisplayHorizon), now: now, format: { when($0) }
    ) {
        lines += personal
    }
    return ClaudeReviewQuestion(
        request: ClaudeReviewRequest(
            context: String(lines.joined(separator: "\n").prefix(claudeReviewContextLimit)),
            meals: labelled.map { .init(label: $0.0, speed: $0.1.carbAbsorption) }
        ),
        mealIds: Dictionary(uniqueKeysWithValues: labelled.map { ($0.0, $0.1.id) }),
        basis: basis,
        askedAt: now
    )
}

// MARK: Track record

/// Both curves of one review from the same Reading, so each can be held against what glucose then did.
public struct ClaudeReviewLogEntry: Codable, Equatable, Sendable {
    public let date: Date
    /// The predicted values at each of `forecastLogOffsets`.
    public let standard: [Double]
    public let reviewed: [Double]
    public let insulinFactor: Double?
    public let mealSpeeds: [CarbAbsorption]
    public let model: String?

    /// Nil for a review that changed nothing, or curves that do not start at the same Reading.
    public init?(_ review: ClaudeReview, standard: Forecast, reviewed: Forecast) {
        guard !review.changesNothing, let start = standard.points.first?.date, reviewed.points.first?.date == start else { return nil }
        func predicted(_ forecast: Forecast) -> [Double] {
            let byOffset = Dictionary(forecast.points.map { (Int(($0.date.timeIntervalSince(start) / 60).rounded()), $0.value) }) { $1 }
            return forecastLogOffsets.compactMap { byOffset[$0].map { ($0 * 100).rounded() / 100 } }
        }
        date = start
        self.standard = predicted(standard)
        self.reviewed = predicted(reviewed)
        guard self.standard.count == forecastLogOffsets.count, self.reviewed.count == forecastLogOffsets.count else { return nil }
        insulinFactor = review.insulinEffect?.factor
        mealSpeeds = review.mealChanges.map(\.to)
        model = review.model
    }
}

/// This device's own record of its reviews, like the Forecast Log. Never synced.
public final class ClaudeReviewLog: @unchecked Sendable {
    public static let retention: TimeInterval = 365 * 86400
    private let file: URL
    private let lock = NSLock()

    public init(file: URL = FileForecastLogStore.defaultDirectory().appending(path: "claude-reviews.json")) {
        self.file = file
    }

    public var entries: [ClaudeReviewLogEntry] { lock.withLock { load() } }

    public func append(_ entry: ClaudeReviewLogEntry) {
        lock.withLock {
            let kept = load().filter { entry.date.timeIntervalSince($0.date) < Self.retention && $0.date != entry.date }
            guard let data = try? JSONEncoder().encode(kept + [entry]) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    private func load() -> [ClaudeReviewLogEntry] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([ClaudeReviewLogEntry].self, from: $0) } ?? []
    }
}

/// The average miss of both curves over the same reviews, `minute` ahead.
public struct ClaudeReviewScore: Equatable, Sendable {
    public let minute: Int
    public let count: Int
    public let standardError: Double
    public let reviewedError: Double
}

public func scoreClaudeReviews(_ entries: [ClaudeReviewLogEntry], history: HistoryStore, atMinute minute: Int = 60, now: Date) -> ClaudeReviewScore? {
    guard let index = forecastLogOffsets.firstIndex(of: minute) else { return nil }
    let misses = entries.compactMap { entry -> (Double, Double)? in
        let target = entry.date.addingTimeInterval(Double(minute) * 60)
        guard target <= now, entry.standard.indices.contains(index), entry.reviewed.indices.contains(index) else { return nil }
        let readings = history.readings(in: target.addingTimeInterval(-1200)...target.addingTimeInterval(1200)).sorted { $0.timestamp < $1.timestamp }
        guard let actual = actualGlucose(at: target, sortedReadings: readings) else { return nil }
        return (abs(entry.standard[index] - actual), abs(entry.reviewed[index] - actual))
    }
    guard !misses.isEmpty else { return nil }
    let count = Double(misses.count)
    return ClaudeReviewScore(
        minute: minute,
        count: misses.count,
        standardError: misses.reduce(0) { $0 + $1.0 } / count,
        reviewedError: misses.reduce(0) { $0 + $1.1 } / count
    )
}
