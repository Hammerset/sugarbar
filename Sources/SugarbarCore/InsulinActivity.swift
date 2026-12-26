import Foundation

/// How hard Bolus insulin is acting at a moment.
public struct InsulinActivityPoint: Equatable, Sendable {
    public let date: Date
    /// Units taking effect per hour, summed over every Bolus still acting.
    public let unitsPerHour: Double

    public init(date: Date, unitsPerHour: Double) {
        self.date = date
        self.unitsPerHour = unitsPerHour
    }
}

/// Insulin activity every `step` through `interval`, from the same model as the Forecast. `doses` must
/// reach `insulinDuration` back before the interval; Basal is not counted. Empty when no Bolus acts in it.
public func insulinActivity(
    doses: [InsulinDose],
    therapy: TherapySettings,
    over interval: ClosedRange<Date>,
    step: TimeInterval = forecastStep
) -> [InsulinActivityPoint] {
    guard step > 0 else { return [] }
    let timing = therapy.insulinPeak > 0 && therapy.insulinPeak * 2 < therapy.insulinDuration ? therapy : .default
    let model = ExponentialInsulinModel(peak: timing.insulinPeak, duration: timing.insulinDuration)
    let boluses = doses.filter { $0.kind == .bolus }

    func point(at date: Date) -> InsulinActivityPoint {
        let perSecond = boluses.reduce(0) { $0 + $1.units * model.activity(after: date.timeIntervalSince($1.timestamp)) }
        return InsulinActivityPoint(date: date, unitsPerHour: perSecond * 3600)
    }

    let span = interval.upperBound.timeIntervalSince(interval.lowerBound)
    var points = stride(from: 0, to: span, by: step).map { point(at: interval.lowerBound.addingTimeInterval($0)) }
    points.append(point(at: interval.upperBound))
    return points.contains { $0.unitsPerHour > 0 } ? points : []
}

/// Insulin activity from History, looking back as far as a Bolus can still act.
/// `end` may lie ahead of `now`; only Boluses given by `now` count.
public func insulinActivityFromHistory(
    _ history: HistoryStore,
    therapy: TherapySettings,
    from start: Date,
    to end: Date,
    now: Date
) -> [InsulinActivityPoint] {
    let lookback = max(therapy.insulinDuration, TherapySettings.default.insulinDuration)
    guard start <= now, start <= end else { return [] }
    return insulinActivity(
        doses: history.doses(in: start.addingTimeInterval(-lookback)...now),
        therapy: therapy,
        over: start...end
    )
}
