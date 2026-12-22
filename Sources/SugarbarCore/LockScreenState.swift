import Foundation

/// Everything the Live Activity and the rectangular widget draw, small enough for an ActivityKit push (4 KB in all).
/// The server and the iPhone both build it with `lockScreenState`, so what is shown never depends on which one sent it.
/// It is decoded by ActivityKit with the default JSON strategies; times are epoch seconds and curves are tenths of mmol/L.
public struct LockScreenState: Codable, Hashable, Sendable {
    public struct Glucose: Codable, Hashable, Sendable {
        /// Unrounded, so the Band and LO/HI come out as they do in the app.
        var v: Double
        var t: Int
        var trend: Int
        /// The 4 hours up to `t` in 5-minute slots, oldest first, the last one at `t`; nil where there is no Reading.
        var past: [Int?]
    }

    public struct Prediction: Codable, Hashable, Sendable {
        /// Every 5 minutes from the Reading, with the uncertainty range around it.
        var mid: [Int]
        var low: [Int]
        var high: [Int]
        var insulin: Double
        var carbs: Int
        var uncertain: Bool
    }

    var glucose: Glucose?
    /// Nil whenever the app withholds the Forecast. Insulin and Carbs on Board come with it, as in the app.
    var forecast: Prediction?
    /// Only while the sensor may still be warming up.
    var activated: Int?
    /// Urgent low, low, high, urgent high.
    var limits: [Double]
    var needsTherapy: Bool
}

public let lockScreenHistorySpan: TimeInterval = 4 * 3600
private let slotLength: TimeInterval = 5 * 60

public func lockScreenState(
    readings: [Reading],
    sensorActivation: Date?,
    forecast: Forecast?,
    settings: Settings,
    now: Date
) -> LockScreenState {
    let thresholds = settings.thresholds
    let latest = readings.max { $0.timestamp < $1.timestamp }
    // The Forecast starts at the latest Reading; one made from another Reading would be drawn at the wrong time.
    let matching = forecast.flatMap { forecast in
        latest.map { !$0.isStale(at: now) && forecast.points.first?.date == $0.timestamp } == true ? forecast : nil
    }
    return LockScreenState(
        glucose: latest.map { latest in
            .init(
                v: latest.value,
                t: Int(latest.timestamp.timeIntervalSince1970),
                trend: latest.trend.apiValue,
                past: slots(readings, endingAt: latest.timestamp)
            )
        },
        forecast: matching.map { forecast in
            let points = forecast.displayPoints
            return .init(
                mid: points.map { tenths($0.value) },
                low: points.map { tenths($0.lower) },
                high: points.map { tenths($0.upper) },
                insulin: (forecast.insulinOnBoard * 10).rounded() / 10,
                carbs: Int(forecast.carbsOnBoard.rounded()),
                uncertain: forecast.isUncertain
            )
        },
        activated: warmUpRemaining(activatedAt: sensorActivation, now: now) == nil
            ? nil : sensorActivation.map { Int($0.timeIntervalSince1970) },
        limits: [thresholds.urgentLow, thresholds.low, thresholds.high, thresholds.urgentHigh],
        needsTherapy: !settings.therapy.isComplete
    )
}

private func tenths(_ value: Double) -> Int { Int((value * 10).rounded()) }

/// The Reading closest to each slot, so a value shown was measured, not averaged.
private func slots(_ readings: [Reading], endingAt end: Date) -> [Int?] {
    let count = Int(lockScreenHistorySpan / slotLength)
    var closest = [(distance: TimeInterval, value: Double)?](repeating: nil, count: count + 1)
    for reading in readings {
        let back = end.timeIntervalSince(reading.timestamp) / slotLength
        let slot = Int(back.rounded())
        guard (0...count).contains(slot) else { continue }
        let distance = abs(back - Double(slot))
        if closest[count - slot].map({ distance < $0.distance }) ?? true { closest[count - slot] = (distance, reading.value) }
    }
    return closest.map { $0.map { tenths($0.value) } }
}

/// A `LockScreenState` as it may be shown at one moment.
public struct LockScreenGlance: Equatable, Sendable {
    public let content: BarContent
    public let readingAt: Date?
    public let warmUpEnds: Date?
    public let thresholds: Thresholds
    /// The Readings of the last 4 hours, split where data is missing.
    public let history: [[Reading]]
    /// Empty when the Forecast is withheld.
    public let forecast: [ForecastPoint]
    public let insulinOnBoard: Double?
    public let carbsOnBoard: Double?
    public let isUncertain: Bool
    public let needsTherapy: Bool
    /// The time the graph is drawn for.
    public let date: Date

    public var isLive: Bool {
        if case .live = content { return true }
        return false
    }

    public var graphDomain: ClosedRange<Date> {
        date.addingTimeInterval(-lockScreenHistorySpan)...max(date, forecast.last?.date ?? date)
    }
}

public extension LockScreenState {
    var latest: Reading? {
        glucose.map { Reading(value: $0.v, timestamp: Date(timeIntervalSince1970: TimeInterval($0.t)), trend: Trend(apiValue: $0.trend)) }
    }

    private var activation: Date? { activated.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    private var thresholds: Thresholds {
        guard limits.count == 4 else { return .standard }
        return Thresholds.validated(urgentLow: limits[0], low: limits[1], high: limits[2], urgentHigh: limits[3]) ?? .standard
    }

    /// When this state stops being true by itself: the Reading turns Stale or the warm-up ends. Nil when it already has.
    func changesAt(after now: Date) -> Date? {
        barContentSchedule(latest: latest, sensorActivation: activation, now: now, thresholds: thresholds).dropFirst().first?.date
    }

    /// `isStale` is the system saying the stale date has passed. It can draw a view before that moment and keep the
    /// picture, so the flag counts as much as the clock. `staysFor` is how long the picture stays up at least: a Reading
    /// that turns Stale within that time is shown as Stale from the start, rather than as live for too long.
    func glance(at now: Date, isStale: Bool = false, staysFor: TimeInterval = 0) -> LockScreenGlance {
        let latest = latest
        let expired = latest?.timestamp.addingTimeInterval(stalenessThreshold + 1)
        let date = isStale ? max(now, expired ?? now) : now
        let content = barContent(latest: latest, sensorActivation: activation, now: date.addingTimeInterval(staysFor), thresholds: thresholds)
        var isLive = false
        if case .live = content { isLive = true }
        let shown = isLive ? forecast : nil
        let start = latest?.timestamp ?? date
        let points = shown.map { forecast in
            zip(forecast.mid, zip(forecast.low, forecast.high)).enumerated().map { index, values in
                ForecastPoint(
                    date: start.addingTimeInterval(Double(index) * forecastStep),
                    value: Double(values.0) / 10, lower: Double(values.1.0) / 10, upper: Double(values.1.1) / 10
                )
            }
        }
        let past = glucose?.past ?? []
        let readings = past.enumerated().compactMap { index, value in
            value.map {
                Reading(value: Double($0) / 10, timestamp: start.addingTimeInterval(Double(index - past.count + 1) * slotLength), trend: .notDetermined)
            }
        }.filter { $0.timestamp >= date.addingTimeInterval(-lockScreenHistorySpan) }
        return LockScreenGlance(
            content: content,
            readingAt: latest?.timestamp,
            warmUpEnds: activation?.addingTimeInterval(warmUpDuration),
            thresholds: thresholds,
            history: splitAtGaps(readings, gap: 30 * 60),
            forecast: points ?? [],
            insulinOnBoard: shown?.insulin,
            carbsOnBoard: shown.map { Double($0.carbs) },
            isUncertain: shown?.uncertain ?? false,
            needsTherapy: needsTherapy,
            date: date
        )
    }
}

/// Keeps the last state for the widget, over the App Group.
public struct LockScreenStateStore: @unchecked Sendable {
    private static let key = "shared.lockScreen.state"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .sugarbarShared) {
        self.defaults = defaults
    }

    public func load() -> LockScreenState? {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(LockScreenState.self, from: $0) }
    }

    public func save(_ state: LockScreenState?) {
        guard let state, let data = try? JSONEncoder().encode(state) else { return defaults.removeObject(forKey: Self.key) }
        defaults.set(data, forKey: Self.key)
    }
}
