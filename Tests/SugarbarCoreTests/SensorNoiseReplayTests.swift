import Foundation
import Testing

@testable import SugarbarCore

/// Recorded Readings as (minutes from the window's start, mmol/L, LibreLinkUp's trend code; 0 = backfilled, no arrow).
private struct NoiseFixture {
    let start: Date
    let rows: [(Double, Double, Int)]

    func date(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    var readings: [Reading] {
        rows.map { Reading(value: $0.1, timestamp: date($0.0), trend: Trend(apiValue: $0.2)) }
    }

    func readings(until minutes: Double) -> [Reading] { readings.filter { $0.timestamp <= date(minutes) } }
}

private let osloCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Oslo")!
    return calendar
}()

private func december(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
    osloCalendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private func bolus(_ units: Double, _ date: Date) -> InsulinDose {
    InsulinDose(kind: .bolus, units: units, timestamp: date, insulinName: nil, deviceName: nil)
}

/// Mon 7 Dec 02:00–03:30: asleep, 5.1 → 3.3 → 5.3 in two dips within half an hour, no carbs, no low after.
private let compressionLow = NoiseFixture(
    start: december(7, 2, 0),
    rows: [
        (1.0, 5.33, 0), (2.0, 5.16, 3), (3.0, 5.16, 3), (4.0, 5.16, 3), (5.0, 5.11, 3), (6.0, 5.16, 0), (7.0, 5.05, 3), (8.1, 5.05, 3),
        (9.0, 4.99, 3), (10.0, 4.99, 3), (11.1, 4.99, 0), (12.0, 5.11, 3), (13.0, 5.22, 3), (14.0, 5.27, 3), (15.0, 5.27, 3), (16.0, 4.99, 0),
        (17.0, 5.16, 3), (18.0, 5.05, 3), (19.0, 5.05, 3), (20.0, 4.94, 3), (21.0, 4.72, 0), (22.0, 4.61, 3), (23.0, 4.55, 3), (25.0, 4.33, 3),
        (26.0, 4.33, 0), (27.0, 4.00, 3), (28.0, 3.83, 2), (29.0, 3.72, 2), (31.0, 4.38, 0), (32.0, 3.94, 3), (33.0, 4.27, 3), (34.0, 4.44, 3),
        (35.0, 4.44, 3), (36.0, 4.33, 0), (37.0, 4.05, 3), (38.0, 3.66, 3), (39.0, 3.44, 3), (40.0, 3.27, 2), (41.0, 4.27, 0), (42.0, 3.66, 3),
        (43.0, 4.11, 3), (44.0, 4.50, 3), (45.0, 4.77, 3), (46.0, 4.83, 0), (48.0, 5.16, 3), (49.0, 5.22, 3), (51.0, 5.05, 0), (52.0, 5.16, 3),
        (53.0, 5.49, 3), (54.0, 5.61, 3), (55.0, 5.61, 3), (56.0, 5.33, 0), (57.0, 5.55, 3), (58.0, 5.49, 3), (59.0, 5.44, 3), (60.0, 5.38, 3),
        (61.0, 5.38, 0), (62.0, 5.55, 3), (63.0, 5.61, 3), (64.0, 5.61, 3), (65.0, 5.66, 3), (66.0, 5.49, 0), (67.0, 5.83, 3), (68.0, 5.88, 3),
        (69.0, 5.99, 3), (70.0, 6.10, 3), (71.0, 5.49, 0), (72.0, 5.94, 3), (73.0, 5.77, 3), (74.0, 5.61, 3), (75.0, 5.44, 3), (76.0, 5.27, 0),
        (78.0, 5.27, 3), (79.0, 5.22, 3), (80.0, 5.22, 3), (81.0, 5.16, 0), (82.0, 5.16, 3), (83.0, 5.11, 3), (84.0, 5.05, 3), (85.0, 5.05, 3),
        (86.0, 5.22, 0), (87.0, 5.11, 3), (88.0, 5.11, 3), (89.0, 5.11, 3)
    ]
)

/// Fri 4 Dec 03:30–04:30: a single dip to 3.4 at 04:04, back at 4.6 ten minutes later.
private let singleDip = NoiseFixture(
    start: december(4, 3, 30),
    rows: [
        (0.1, 4.66, 3), (1.1, 4.61, 3), (2.1, 4.55, 3), (3.1, 4.55, 3), (4.2, 4.50, 3), (5.2, 4.50, 3), (6.1, 4.44, 3), (7.1, 4.38, 3),
        (8.1, 4.38, 3), (9.2, 4.44, 3), (10.1, 4.50, 3), (11.1, 4.50, 3), (12.1, 4.50, 3), (13.1, 4.44, 3), (14.1, 4.38, 3), (15.1, 4.33, 3),
        (16.1, 4.33, 3), (17.1, 4.33, 3), (18.1, 4.33, 3), (19.1, 4.27, 3), (20.1, 4.27, 3), (21.1, 4.27, 3), (22.1, 4.27, 3), (23.1, 4.22, 3),
        (24.1, 4.22, 3), (25.1, 4.27, 3), (26.1, 4.38, 3), (27.1, 4.50, 3), (28.1, 4.55, 3), (29.1, 4.44, 3), (30.1, 4.27, 3), (31.1, 4.05, 3),
        (32.1, 3.77, 3), (33.1, 3.55, 3), (34.1, 3.39, 3), (35.1, 3.44, 3), (36.1, 3.66, 3), (37.1, 3.94, 3), (38.1, 4.11, 3), (39.1, 4.27, 3),
        (40.1, 4.33, 3), (41.1, 4.38, 3), (42.1, 4.44, 3), (43.1, 4.55, 3), (44.1, 4.61, 3), (45.1, 4.55, 3), (46.1, 4.55, 3), (47.1, 4.50, 3),
        (48.1, 4.38, 3), (49.1, 4.27, 3), (50.1, 4.16, 3), (51.1, 4.11, 3), (52.1, 4.00, 3), (53.1, 4.00, 3), (54.1, 4.00, 3), (55.1, 4.00, 3),
        (56.1, 4.00, 3), (57.1, 3.94, 3), (58.1, 3.94, 3), (59.1, 3.94, 3)
    ]
)

/// Sun 6 Dec 18:00–19:00: 7.2 → 9.9 → 7.4 in half an hour; the arrow stayed stable through the fall and a second CGM read flat.
private let jumpyEvening = NoiseFixture(
    start: december(6, 18, 0),
    rows: [
        (0.0, 8.21, 3), (1.1, 8.10, 3), (2.0, 7.94, 3), (3.0, 7.83, 3), (4.0, 7.66, 3), (5.0, 7.49, 3), (6.0, 7.44, 3), (7.0, 7.44, 3),
        (8.0, 7.21, 3), (9.1, 7.16, 3), (10.0, 7.16, 3), (11.1, 7.21, 3), (12.0, 7.27, 3), (13.1, 7.33, 3), (14.1, 7.38, 3), (15.0, 7.49, 3),
        (16.1, 7.60, 3), (17.0, 7.71, 3), (18.0, 7.77, 3), (19.1, 7.88, 3), (20.0, 7.99, 3), (21.0, 8.10, 3), (22.1, 8.27, 3), (23.0, 8.60, 3),
        (24.0, 8.82, 3), (25.1, 8.99, 3), (26.1, 9.16, 4), (27.1, 9.27, 4), (28.1, 9.32, 4), (29.0, 9.49, 4), (30.0, 9.60, 4), (31.1, 9.77, 4),
        (32.0, 9.88, 4), (33.0, 9.88, 4), (34.0, 9.77, 4), (35.0, 9.55, 3), (36.0, 9.38, 3), (37.0, 9.16, 3), (38.0, 8.77, 3), (39.0, 8.55, 3),
        (40.0, 8.32, 3), (41.0, 8.10, 3), (42.0, 7.94, 3), (43.0, 7.77, 3), (44.0, 7.60, 3), (45.0, 7.49, 3), (46.0, 7.44, 3), (47.0, 7.44, 3),
        (48.0, 7.44, 3), (49.0, 7.44, 3), (50.0, 7.55, 3), (51.0, 7.66, 3), (52.0, 7.77, 3), (53.0, 7.55, 3), (54.0, 7.38, 3), (55.0, 7.27, 3),
        (56.0, 7.27, 3), (57.0, 7.49, 3), (58.0, 7.83, 3), (59.0, 8.16, 3)
    ]
)

@Suite struct SensorNoiseReplayTests {
    private func lows(_ fixture: NoiseFixture, meals: [Meal] = []) -> [SensorArtifact] {
        compressionLows(readings: fixture.readings, meals: meals, thresholds: .standard, calendar: osloCalendar)
    }

    @Test func theCompressionLowOf7DecIsOneArtifact() throws {
        let artifacts = lows(compressionLow)
        let artifact = try #require(artifacts.first)
        #expect(artifacts.count == 1)
        #expect(artifact.start <= december(7, 2, 28) && artifact.end >= december(7, 2, 42))
        #expect(abs(artifact.lowest.value - 3.27) < 0.01)
        #expect(artifact.end < december(7, 3, 0))
    }

    @Test func theSingleDipOf4DecIsAnArtifact() throws {
        let artifacts = lows(singleDip)
        let artifact = try #require(artifacts.first)
        #expect(artifacts.count == 1)
        #expect(artifact.start <= december(4, 4, 2) && artifact.end >= december(4, 4, 6))
        #expect(artifact.end < december(4, 4, 20))
    }

    @Test func aLowWithCarbsLoggedAfterItIsReal() {
        let treated = Meal(timestamp: december(7, 2, 45), carbsGrams: 15, summary: "Juice")
        #expect(lows(compressionLow, meals: [treated]).isEmpty)
    }

    @Test func theSameDipInTheDaytimeIsLeftAlone() {
        let noon = NoiseFixture(start: december(7, 12, 0), rows: compressionLow.rows)
        #expect(lows(noon).isEmpty)
    }

    @Test func aDipIsOnlyFoundOnceItHasRecovered() {
        let atTheBottom = compressionLow.readings(until: 40)
        #expect(compressionLows(readings: atTheBottom, meals: [], thresholds: .standard, calendar: osloCalendar)
            .allSatisfy { $0.end < compressionLow.date(36) })
        #expect(Band(mmolPerL: atTheBottom.last!.value, thresholds: .standard) == .low)
    }

    @Test func artifactsAreLeftOutOfTimeInRange() throws {
        let readings = compressionLow.readings
        #expect(try #require(timeInRange(readings)).lowPercent > 5)
        #expect(try #require(timeInRange(readings.excluding(lows(compressionLow)))).lowPercent == 0)
    }

    @Test func artifactsAreLeftOutOfCalibrationWithoutATailAfterThem() {
        let therapy = TherapySettings(insulinSensitivity: 3, carbRatio: 12, insulinDuration: 5 * 3600)
        let timeline = labelCalibrationEpisodes(
            readings: compressionLow.readings, doses: [bolus(1, december(7, 0, 7))], meals: [],
            therapy: therapy, excludedDays: [], calendar: osloCalendar
        )
        #expect(timeline.label(at: december(7, 2, 40)) == .excluded(.sensorArtifact))
        #expect(timeline.label(at: december(7, 2, 10))?.episodeKind != nil)
        #expect(timeline.label(at: december(7, 3, 20))?.episodeKind != nil)
    }

    @Test func theForecastsTrendIgnoresTheDip() throws {
        let now = compressionLow.date(49)
        let result = try #require(forecast(
            readings: compressionLow.readings(until: 49), doses: [], meals: [],
            therapy: TherapySettings(insulinSensitivity: 3, carbRatio: 12), thresholds: .standard,
            sensorActivation: nil, now: now, calendar: osloCalendar
        ))
        #expect(abs(try #require(result.trendRate)) < 0.05)
        #expect(result.highCrossing == nil)
    }

    private let therapy = TherapySettings(
        insulinSensitivity: 3, carbRatio: 12, insulinDuration: 5 * 3600, insulinPeak: 75 * 60,
        carbAbsorptionTime: 3 * 3600, fastCarbAbsorptionTime: 1.2 * 3600, slowCarbAbsorptionTime: 4.5 * 3600
    )

    private var eveningDoses: [InsulinDose] {
        [(13, 27, 4.5), (15, 9, 4.0), (15, 30, 3.0), (17, 38, 1.5), (17, 56, 1.0), (18, 36, 1.5)].map { bolus($0.2, december(6, $0.0, $0.1)) }
    }

    private var eveningMeals: [Meal] {
        [
            Meal(timestamp: december(6, 13, 25), carbsGrams: 45, summary: "Bread"),
            Meal(timestamp: december(6, 13, 25), carbsGrams: 18, summary: "Juice", carbAbsorption: .fast),
            Meal(timestamp: december(6, 15, 15), carbsGrams: 75, summary: "Pizza", carbAbsorption: .slow),
            Meal(timestamp: december(6, 16, 21), carbsGrams: 48, summary: "Cake"),
            Meal(timestamp: december(6, 16, 56), carbsGrams: 15, summary: "Sweets", carbAbsorption: .fast),
        ]
    }

    private func eveningForecast(atMinute minute: Double, arrow: Trend? = nil) throws -> (Forecast, Reading) {
        var readings = jumpyEvening.readings(until: minute)
        if let arrow, let last = readings.popLast() {
            readings.append(Reading(value: last.value, timestamp: last.timestamp, trend: arrow))
        }
        let latest = try #require(readings.last)
        let result = try #require(forecast(
            readings: readings, doses: eveningDoses, meals: eveningMeals, therapy: therapy,
            thresholds: .standard, sensorActivation: nil, now: latest.timestamp, calendar: osloCalendar
        ))
        return (result, latest)
    }

    private func warnings(_ forecast: Forecast, _ latest: Reading) -> Set<String> {
        var settings = AlertSettings.default
        settings.isEnabled = true
        settings.fallingFastThreshold = 7
        settings.predictedLowThreshold = 7
        return Set(forecastAlertConditions(
            forecast: forecast, latest: latest, now: latest.timestamp, thresholds: .standard, settings: settings
        ).map(\.family))
    }

    @Test func at1845TheSlopeAloneDoesNotWarn() throws {
        let (result, latest) = try eveningForecast(atMinute: 45)
        #expect(try #require(result.trendRate) < -0.15)
        #expect(result.sensorTrend == .stable)
        #expect(result.trendIsUncertain)
        #expect(warnings(result, latest).isDisjoint(with: [ForecastAlertFamily.fallingFast, ForecastAlertFamily.low]))

        let (agreeing, falling) = try eveningForecast(atMinute: 45, arrow: .fallingQuickly)
        #expect(!agreeing.trendIsUncertain)
        #expect(warnings(agreeing, falling).contains(ForecastAlertFamily.fallingFast))
    }

    @Test func theSnapshotGivesTheArrowTheRateAndThatTheyDisagree() throws {
        let (result, latest) = try eveningForecast(atMinute: 45)
        let text = claudeSnapshot(
            readings: jumpyEvening.readings(until: 45), doses: eveningDoses, meals: eveningMeals, latest: latest,
            sensorActivation: nil, forecast: result, forecastReview: nil,
            settings: Settings(thresholds: .standard, pollCadence: 60, selectedPatientId: nil, disclaimerAcknowledged: true, therapy: therapy),
            suggestions: [], window: .fourHours, now: latest.timestamp, timeZone: osloCalendar.timeZone
        )
        #expect(text.contains("Glucose 7.5, sensor arrow → stable, computed -0.18 mmol/L per min (they disagree: treat the trend as uncertain), read 18:45"))
    }
}
