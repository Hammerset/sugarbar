import Foundation

/// A stretch of Readings taken for the sensor rather than glucose: a compression low.
public struct SensorArtifact: Equatable, Sendable {
    /// The first and last Reading taken for the artifact.
    public let start: Date
    public let end: Date
    public let lowest: Reading

    public init(start: Date, end: Date, lowest: Reading) {
        self.start = start
        self.end = end
        self.lowest = lowest
    }

    public func contains(_ date: Date) -> Bool { start <= date && date <= end }
}

public struct CompressionLowRules: Equatable, Sendable {
    /// A Low Reading this far under the highest Reading of the `fallWindow` before it...
    public var fall = 1.0
    public var fallWindow: TimeInterval = 15 * 60
    /// ...and this far under the highest Reading of the `recoveryWindow` after it.
    public var recovery = 1.0
    public var recoveryWindow: TimeInterval = 20 * 60
    /// A Meal from the start of the fall until this long after the Low Reading makes it a treated low.
    public var carbsAfter: TimeInterval = 30 * 60
    /// Lying on the sensor happens asleep: only from this hour until `nightEndHour`, local time.
    public var nightStartHour = 23
    public var nightEndHour = 7

    public init() {}

    public static let `default` = CompressionLowRules()

    func isNight(_ date: Date, calendar: Calendar) -> Bool {
        let hour = calendar.component(.hour, from: date)
        return nightStartHour <= nightEndHour
            ? hour >= nightStartHour && hour < nightEndHour
            : hour >= nightStartHour || hour < nightEndHour
    }
}

/// Found only once the recovery is in `readings`, so the latest Reading is never part of one.
public func compressionLows(
    readings: [Reading],
    meals: [Meal],
    thresholds: Thresholds,
    rules: CompressionLowRules = .default,
    calendar: Calendar = .current
) -> [SensorArtifact] {
    guard readings.contains(where: { $0.value < thresholds.low }) else { return [] }
    let readings = readings.sorted { $0.timestamp < $1.timestamp }
    let carbs = meals.filter(\.isEaten).map(\.timestamp)

    var spans: [ClosedRange<Int>] = []
    for index in readings.indices where readings[index].value < thresholds.low {
        let low = readings[index]
        guard rules.isNight(low.timestamp, calendar: calendar) else { continue }
        let from = readings.partitioningIndex { $0.timestamp >= low.timestamp.addingTimeInterval(-rules.fallWindow) }
        let until = readings.partitioningIndex { $0.timestamp > low.timestamp.addingTimeInterval(rules.recoveryWindow) }
        guard from < index, index + 1 < until else { continue }
        var before = from
        for candidate in from..<index where readings[candidate].value >= readings[before].value { before = candidate }
        var after = index + 1
        for candidate in (index + 1)..<until where readings[candidate].value > readings[after].value { after = candidate }
        guard readings[before].value - low.value > rules.fall, readings[after].value - low.value > rules.recovery else { continue }
        let treated = readings[before].timestamp...low.timestamp.addingTimeInterval(rules.carbsAfter)
        if carbs.contains(where: treated.contains) { continue }
        if let last = spans.last, before <= last.upperBound {
            spans[spans.count - 1] = last.lowerBound...max(last.upperBound, after - 1)
        } else {
            spans.append((before + 1)...(after - 1))
        }
    }
    return spans.map { span in
        SensorArtifact(
            start: readings[span.lowerBound].timestamp,
            end: readings[span.upperBound].timestamp,
            lowest: readings[span].min { $0.value < $1.value }!
        )
    }
}

public extension [Reading] {
    func excluding(_ artifacts: [SensorArtifact]) -> [Reading] {
        artifacts.isEmpty ? self : filter { reading in !artifacts.contains { $0.contains(reading.timestamp) } }
    }
}

public extension [SensorArtifact] {
    /// How long the artifacts last in all, for saying what a figure leaves out.
    var totalDuration: TimeInterval { reduce(0) { $0 + $1.end.timeIntervalSince($1.start) } }
}
