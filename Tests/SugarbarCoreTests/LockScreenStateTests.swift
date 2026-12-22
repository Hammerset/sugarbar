import Foundation
import Testing
@testable import SugarbarCore

private let now = Date(timeIntervalSince1970: 1_790_000_000)

private func readings(every step: TimeInterval = 60, hours: Double = 5, endingAt end: Date = now, value: (TimeInterval) -> Double = { 7 + 2 * sin($0 / 3000) }) -> [Reading] {
    stride(from: hours * 3600, through: 0, by: -step).map {
        Reading(value: value($0), timestamp: end.addingTimeInterval(-$0), trend: .falling)
    }
}

private let bolus = InsulinDose(kind: .bolus, units: 4, timestamp: now.addingTimeInterval(-3600), insulinName: nil, deviceName: nil)
private let meal = Meal(timestamp: now.addingTimeInterval(-3600), carbsGrams: 45, summary: "Test")

private var settings: Settings {
    var settings = Settings.default
    settings.therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)
    return settings
}

private func state(_ readings: [Reading], activation: Date? = nil, settings: Settings = settings, now: Date = now) -> LockScreenState {
    let prediction = forecast(
        readings: readings,
        doses: [bolus],
        meals: [meal],
        therapy: settings.therapy, thresholds: settings.thresholds, sensorActivation: activation, now: now
    )
    return lockScreenState(readings: readings, sensorActivation: activation, forecast: prediction, settings: settings, now: now)
}

@Suite struct LockScreenStateTests {
    @Test func aFullStateSurvivesTheDefaultJSONCodingAndLeavesRoomInA4KBPush() throws {
        // LO to HI in one graph, so every number is as long as it gets.
        let full = state(readings { 20 + 7 * sin($0 / 900) })
        let data = try JSONEncoder().encode(full)
        #expect(try JSONDecoder().decode(LockScreenState.self, from: data) == full)
        #expect(full.glucose?.past.count == 49)
        #expect(full.forecast?.mid.count == 37)
        #expect(data.count < 1500)
    }

    @Test func theGlanceShowsTheSameNumbersAsTheForecastItWasMadeFrom() throws {
        let readings = readings()
        let glance = state(readings).glance(at: now)
        let expected = try #require(forecast(
            readings: readings,
            doses: [bolus],
            meals: [meal],
            therapy: settings.therapy, thresholds: settings.thresholds, sensorActivation: nil, now: now
        ))
        #expect(glance.content == .live(value: 7, band: .inRange, trend: .falling, outOfRange: nil))
        #expect(glance.forecast.map(\.date) == expected.displayPoints.map(\.date))
        #expect(zip(glance.forecast, expected.displayPoints).allSatisfy { abs($0.value - $1.value) <= 0.051 && abs($0.lower - $1.lower) <= 0.051 })
        #expect(abs((glance.insulinOnBoard ?? 0) - expected.insulinOnBoard) <= 0.051)
        #expect(abs((glance.carbsOnBoard ?? 0) - expected.carbsOnBoard) <= 0.51)
        #expect(glance.history.count == 1)
        #expect(glance.history[0].first?.timestamp == now.addingTimeInterval(-4 * 3600))
        #expect(glance.graphDomain == now.addingTimeInterval(-4 * 3600)...now.addingTimeInterval(3 * 3600))
    }

    @Test func onceStaleTheNumberIsNotLiveAndTheForecastAndOnBoardAreGone() {
        let state = state(readings())
        #expect(state.changesAt(after: now) == now.addingTimeInterval(301))
        #expect(state.glance(at: now.addingTimeInterval(300)).isLive)

        let old = state.glance(at: now.addingTimeInterval(301))
        #expect(old.content == .stale(value: 7, band: .inRange, outOfRange: nil))
        #expect(old.forecast.isEmpty)
        #expect(old.insulinOnBoard == nil && old.carbsOnBoard == nil)
        #expect(old.readingAt == now)
        #expect(state.changesAt(after: now.addingTimeInterval(301)) == nil)
    }

    @Test func theSystemsStaleFlagCountsEvenWhenTheViewIsDrawnEarly() {
        let glance = state(readings()).glance(at: now.addingTimeInterval(10), isStale: true)
        #expect(!glance.isLive)
        #expect(glance.forecast.isEmpty)
    }

    @Test func aPictureThatStaysUpIsNeverLiveForLongerThanTheReadingIs() {
        let state = state(readings())
        let stay = LiveActivityLifetime.shortestStaleDelay
        #expect(state.glance(at: now.addingTimeInterval(180), staysFor: stay).isLive)
        let late = state.glance(at: now.addingTimeInterval(181), staysFor: stay)
        #expect(!late.isLive && late.forecast.isEmpty)
        #expect(late.date == now.addingTimeInterval(181))
    }

    @Test func hoursAfterTheLastPushNoReadingsAreLeftInTheGraph() {
        let glance = state(readings()).glance(at: now.addingTimeInterval(5 * 3600))
        #expect(glance.history.isEmpty)
        #expect(!glance.isLive)
    }

    @Test func theForecastIsWithheldWhereTheAppWithholdsIt() {
        #expect(state(readings { _ in 30 }).forecast == nil)
        #expect(state(readings(), activation: now.addingTimeInterval(-600)).forecast == nil)
        #expect(state(readings(endingAt: now.addingTimeInterval(-400))).forecast == nil)

        let withoutTherapy = state(readings(), settings: .default)
        #expect(withoutTherapy.forecast == nil)
        #expect(withoutTherapy.glance(at: now).needsTherapy)
        #expect(withoutTherapy.glance(at: now).isLive)
    }

    @Test func aForecastFromAnotherReadingIsNotDrawn() {
        let earlier = readings(endingAt: now.addingTimeInterval(-60))
        let old = forecast(readings: earlier, doses: [], meals: [], therapy: settings.therapy, thresholds: .standard, sensorActivation: nil, now: now)
        #expect(old != nil)
        #expect(lockScreenState(readings: readings(), sensorActivation: nil, forecast: old, settings: settings, now: now).forecast == nil)
    }

    @Test func warmUpShowsNoNumberUntilTheFirstReading() {
        let activation = now.addingTimeInterval(-600)
        let warming = lockScreenState(readings: [], sensorActivation: activation, forecast: nil, settings: settings, now: now)
        #expect(warming.glance(at: now).content == .warmingUp(remaining: 3000))
        #expect(warming.glance(at: now).warmUpEnds == activation.addingTimeInterval(3600))
        #expect(warming.changesAt(after: now) == activation.addingTimeInterval(3600))
        #expect(warming.glance(at: activation.addingTimeInterval(3601)).content == .empty)
    }

    @Test(arguments: [(2.997, Band.urgentLow), (3.885, .low), (9.99, .inRange), (13.93, .urgentHigh)])
    func roundingNeverMovesAReadingToAnotherBand(value: Double, band: Band) {
        #expect(state(readings { _ in value }).glance(at: now).content == .live(value: value, band: band, trend: .falling, outOfRange: nil))
    }

    @Test func aGapStaysAGapAndTheGraphPointsLibreLinkUpGivesStayALine() {
        let withGap = readings().filter { !(3600...7200).contains(now.timeIntervalSince($0.timestamp)) }
        #expect(state(withGap).glance(at: now).history.count == 2)
        #expect(state(readings(every: 15 * 60)).glance(at: now).history.count == 1)
    }
}

@Test func onlyAnOpenAppStartsOrRestartsALiveActivity() {
    let old = now.addingTimeInterval(-3 * 3600)
    #expect(liveActivityStep(isOn: true, inForeground: true, runningSince: nil, now: now) == .start)
    #expect(liveActivityStep(isOn: true, inForeground: false, runningSince: nil, now: now) == .none)
    #expect(liveActivityStep(isOn: true, inForeground: true, runningSince: old, now: now) == .restart)
    #expect(liveActivityStep(isOn: true, inForeground: false, runningSince: old, now: now) == .update)
    #expect(liveActivityStep(isOn: true, inForeground: true, runningSince: now, now: now) == .update)
    #expect(liveActivityStep(isOn: false, inForeground: true, runningSince: old, now: now) == .none)
}
