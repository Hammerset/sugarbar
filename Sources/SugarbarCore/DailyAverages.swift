import Foundation

/// Insulin, carbs and glucose for a stretch of whole days, as averages per day.
public struct DailyAverages: Equatable, Sendable {
    public let interval: ClosedRange<Date>
    public let days: Int
    /// Days with at least one Dose; the insulin averages divide by this.
    public let insulinDays: Int
    /// Days with at least one eaten Meal; the carb average divides by this.
    public let carbDays: Int
    public let bolusPerDay: Double?
    public let basalPerDay: Double?
    public let carbsPerDay: Double?
    public let averageGlucose: Double?
}

/// Days are 24-hour slices counted back from the interval's end, so none is partial. A day with
/// no Dose or no Meal is taken as not logged and left out of that average instead of counting as zero.
public func dailyAverages(readings: [Reading], doses: [InsulinDose], meals: [Meal], in interval: ClosedRange<Date>) -> DailyAverages {
    let day: TimeInterval = 86400
    let days = max(1, Int((interval.upperBound.timeIntervalSince(interval.lowerBound) / day).rounded()))
    func slice(_ date: Date) -> Int? {
        guard interval.contains(date) else { return nil }
        return min(days - 1, Int(interval.upperBound.timeIntervalSince(date) / day))
    }

    let counted = doses.filter { slice($0.timestamp) != nil }
    let eaten = meals.filter { $0.isEaten && slice($0.timestamp) != nil }
    let insulinDays = Set(counted.compactMap { slice($0.timestamp) }).count
    let carbDays = Set(eaten.compactMap { slice($0.timestamp) }).count
    let totals = insulinTotals(counted)

    let slots = Dictionary(grouping: readings.filter { interval.contains($0.timestamp) }) {
        Int(floor($0.timestamp.timeIntervalSince1970 / timeInRangeSlot))
    }
    let slotMeans = slots.values.map { $0.reduce(0) { $0 + $1.value } / Double($0.count) }

    return DailyAverages(
        interval: interval,
        days: days,
        insulinDays: insulinDays,
        carbDays: carbDays,
        bolusPerDay: insulinDays > 0 ? totals.bolus / Double(insulinDays) : nil,
        basalPerDay: insulinDays > 0 ? totals.basal / Double(insulinDays) : nil,
        carbsPerDay: carbDays > 0 ? carbTotal(eaten) / Double(carbDays) : nil,
        averageGlucose: slotMeans.isEmpty ? nil : slotMeans.reduce(0, +) / Double(slotMeans.count)
    )
}

/// The interval cut into consecutive blocks of `blockDays`, oldest first, to show how the averages move.
public func dailyAverageBlocks(readings: [Reading], doses: [InsulinDose], meals: [Meal], in interval: ClosedRange<Date>, blockDays: Int = 30) -> [DailyAverages] {
    let block = Double(blockDays) * 86400
    let count = Int((interval.upperBound.timeIntervalSince(interval.lowerBound) / block).rounded())
    guard count > 1 else { return [] }
    return (0..<count).reversed().map { index in
        let end = interval.upperBound.addingTimeInterval(-Double(index) * block)
        let start = end.addingTimeInterval(-block)
        // A record exactly on a boundary belongs to the newer block only.
        let range = start...(index == 0 ? end : end.addingTimeInterval(-1))
        return dailyAverages(readings: readings, doses: doses, meals: meals, in: range)
    }
}
