import Foundation
import Testing

@testable import SugarbarCore

@Suite struct AlertPolicyTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let enabled = AlertSettings(
        isEnabled: true,
        enabledLevels: Set(AlertLevel.allCases),
        lowRepeatInterval: 20 * 60,
        highRepeatInterval: 60 * 60
    )

    private func step(
        _ value: Double,
        at minutes: Double,
        state: AlertState,
        settings: AlertSettings? = nil,
        readingAge: TimeInterval = 60,
        sensorActivation: Date? = nil
    ) -> AlertDecision {
        let settings = settings ?? enabled
        let now = start.addingTimeInterval(minutes * 60)
        let reading = Reading(value: value, timestamp: now.addingTimeInterval(-readingAge), trend: .falling)
        let conditions = glucoseAlertConditions(
            latest: reading, sensorActivation: sensorActivation, now: now,
            thresholds: .standard, settings: settings
        )
        return evaluateAlerts(conditions: conditions, state: state, now: now, snoozedUntil: settings.snoozedUntil)
    }

    @Test func entersLowWithValueAndTrendInTitle() {
        let decision = step(3.6, at: 0, state: AlertState())
        #expect(decision.notifications.map(\.title) == ["Low: 3.6 ↘"])
        #expect(decision.notifications.first?.reason == .entered)
    }

    @Test func staysQuietWithinRepeatIntervalThenRepeats() {
        let first = step(3.6, at: 0, state: AlertState())
        let quiet = step(3.5, at: 10, state: first.state)
        #expect(quiet.notifications.isEmpty)
        let repeated = step(3.5, at: 20, state: quiet.state)
        #expect(repeated.notifications.map(\.reason) == [.repeated])
        #expect(repeated.notifications.first?.title == "Still low: 3.5 ↘")
    }

    @Test func highUsesItsOwnRepeatInterval() {
        let first = step(11, at: 0, state: AlertState())
        #expect(step(11, at: 59, state: first.state).notifications.isEmpty)
        #expect(step(11, at: 60, state: first.state).notifications.count == 1)
    }

    @Test func escalatesToUrgentButNotBackDown() {
        let low = step(3.6, at: 0, state: AlertState())
        let urgent = step(2.8, at: 5, state: low.state)
        #expect(urgent.notifications.map(\.reason) == [.escalated])
        #expect(urgent.notifications.first?.isUrgent == true)
        #expect(step(3.5, at: 10, state: urgent.state).notifications.isEmpty)
    }

    @Test func returnToRangeResetsAndResolves() {
        let low = step(3.6, at: 0, state: AlertState())
        let back = step(5.5, at: 5, state: low.state)
        #expect(back.notifications.isEmpty)
        #expect(back.resolvedFamilies == [GlucoseAlertFamily.low])
        #expect(back.state == AlertState())
        #expect(step(3.7, at: 6, state: back.state).notifications.map(\.reason) == [.entered])
    }

    @Test func staleReadingNeitherAlertsNorResets() {
        let low = step(3.6, at: 0, state: AlertState())
        let stale = step(5.5, at: 30, state: low.state, readingAge: 10 * 60)
        #expect(stale.notifications.isEmpty)
        #expect(stale.state == low.state)
        #expect(step(3.0, at: 0, state: AlertState(), readingAge: 10 * 60).notifications.isEmpty)
    }

    @Test func aFreshReadingAlertsDuringWarmUpAndAStaleOneDoesNot() {
        let warmingUp = start.addingTimeInterval(-10 * 60)
        #expect(step(3.0, at: 0, state: AlertState(), sensorActivation: warmingUp).notifications.map(\.reason) == [.entered])
        #expect(step(3.0, at: 0, state: AlertState(), readingAge: 10 * 60, sensorActivation: warmingUp).notifications.isEmpty)
    }

    @Test func snoozeSuppressesWithoutRecordingSoItFiresAfterwards() {
        var snoozed = enabled
        snoozed.snoozedUntil = start.addingTimeInterval(30 * 60)
        let during = step(3.6, at: 0, state: AlertState(), settings: snoozed)
        #expect(during.notifications.isEmpty)
        #expect(step(3.6, at: 31, state: during.state, settings: snoozed).notifications.map(\.reason) == [.entered])
    }

    @Test func disabledUrgentLevelFallsBackToItsSibling() {
        var settings = enabled
        settings.enabledLevels = [.low]
        #expect(step(2.5, at: 0, state: AlertState(), settings: settings).notifications.map(\.title) == ["Low: 2.5 ↘"])
        settings.enabledLevels = [.urgentLow]
        #expect(step(3.6, at: 0, state: AlertState(), settings: settings).notifications.isEmpty)
    }

    @Test func offByDefaultAndHighsOffOnceEnabled() {
        #expect(step(2.5, at: 0, state: AlertState(), settings: .default).notifications.isEmpty)
        var settings = AlertSettings.default
        settings.isEnabled = true
        #expect(step(15, at: 0, state: AlertState(), settings: settings).notifications.isEmpty)
        #expect(step(2.5, at: 0, state: AlertState(), settings: settings).notifications.count == 1)
    }

    @Test func independentFamiliesDebounceSeparately() {
        let other = AlertCondition(
            family: "forecast.low", rank: 0, repeatInterval: 600,
            title: "t", repeatTitle: "r", body: "b", isUrgent: false
        )
        let low = step(3.6, at: 0, state: AlertState())
        let now = start.addingTimeInterval(60)
        let bandOnly = glucoseAlertConditions(
            latest: Reading(value: 3.6, timestamp: now, trend: .falling), sensorActivation: nil,
            now: now, thresholds: .standard, settings: enabled
        ) ?? []
        let decision = evaluateAlerts(conditions: bandOnly + [other], state: low.state, now: now)
        #expect(decision.notifications.map(\.family) == ["forecast.low"])
    }
}

@Suite struct AlertSettingsStorageTests {
    @Test func decodesWhenFieldsAreMissing() throws {
        let decoded = try JSONDecoder().decode(AlertSettings.self, from: Data(#"{"isEnabled":true}"#.utf8))
        var expected = AlertSettings.default
        expected.isEnabled = true
        #expect(decoded == expected)
    }

    @Test func storedSettingsWithoutPredictionsGetDefaultsAndLeadsAreClamped() throws {
        let json = #"{"isEnabled":true,"enabledLevels":["low"],"lowRepeatInterval":1200,"highRepeatInterval":3600,"predictedHighLead":99999}"#
        let decoded = try JSONDecoder().decode(AlertSettings.self, from: Data(json.utf8))
        #expect(decoded.predictsLow)
        #expect(decoded.predictedLowLead == 30 * 60)
        #expect(!decoded.predictsHigh)
        #expect(decoded.predictedHighLead == AlertSettings.predictionLeadRange.upperBound)
    }

    @Test func roundTripsThroughSettingsStore() {
        let scratch = TestDefaults()
        defer { scratch.remove() }
        let defaults = scratch.defaults
        let store = UserDefaultsSettingsStore(defaults: defaults)
        #expect(store.load().alerts == .default)
        var settings = Settings.default
        settings.alerts.isEnabled = true
        settings.alerts.enabledLevels = [.urgentLow, .urgentHigh]
        store.save(settings)
        #expect(store.load().alerts == settings.alerts)
    }
}

@Suite struct ForecastAlertTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var settings: AlertSettings {
        var settings = AlertSettings.default
        settings.isEnabled = true
        settings.predictsHigh = true
        return settings
    }

    /// Falls in a straight line from `value` to 3.85 at `lowIn` minutes from now, then levels off; flat without `lowIn`.
    private func headingLow(
        from value: Double, lowIn: Double?, at date: Date? = nil, hasRecentReadings: Bool = true, highIn: Double? = nil
    ) -> Forecast {
        let now = date ?? self.now
        let anchor = now.addingTimeInterval(-60)
        let points = stride(from: 0.0, through: 180, by: 5).map { minutes -> ForecastPoint in
            let date = anchor.addingTimeInterval(minutes * 60)
            guard let lowIn else { return ForecastPoint(date: date, value: value) }
            let fraction = min(1, date.timeIntervalSince(now) / (lowIn * 60))
            return ForecastPoint(date: date, value: value - (value - 3.85) * max(0, fraction))
        }
        return Forecast(
            points: points, insulinOnBoard: 0, carbsOnBoard: 0, lowCrossing: nil,
            highCrossing: highIn.map { now.addingTimeInterval($0 * 60) }, hasRecentReadings: hasRecentReadings
        )
    }

    private func conditions(
        value: Double,
        lowIn: Double? = nil,
        highIn: Double? = nil,
        settings: AlertSettings? = nil,
        alerting: Set<String> = []
    ) -> [AlertCondition] {
        let latest = Reading(value: value, timestamp: now.addingTimeInterval(-60), trend: .falling)
        let forecast = headingLow(from: value, lowIn: lowIn, highIn: highIn)
        return forecastAlertConditions(
            forecast: forecast, latest: latest, now: now, thresholds: .standard,
            settings: settings ?? self.settings, alerting: alerting
        )
    }

    @Test func warnsOnlyForCrossingsInsideTheirLeadTime() {
        let low = conditions(value: 4.6, lowIn: 19)
        #expect(low.map(\.family) == [ForecastAlertFamily.low])
        #expect(low.first?.title == "Heading low: 4.6 ↘")
        #expect(low.first?.body == "Predicted below 3.9 in about 20 min. Check, and consider carbs.")
        #expect(conditions(value: 4.6, lowIn: 45).isEmpty)
        #expect(conditions(value: 9, highIn: 55).map(\.family) == [ForecastAlertFamily.high])
        #expect(conditions(value: 9, highIn: 65).isEmpty)
    }

    @Test func quietWhenAlreadyPastTheThreshold() {
        #expect(conditions(value: 3.6, lowIn: 10).isEmpty)
        #expect(conditions(value: 11, highIn: 10).isEmpty)
    }

    @Test func predictedHighIsOffByDefault() {
        var defaults = AlertSettings.default
        defaults.isEnabled = true
        #expect(conditions(value: 9, highIn: 10, settings: defaults).isEmpty)
        #expect(conditions(value: 4.6, lowIn: 10, settings: .default).isEmpty)
    }

    @Test func aMealPlanStillAheadDoesNotHideHeadingLow() throws {
        let therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)
        let latest = Reading(value: 7, timestamp: now, trend: .notDetermined)
        let earlier = [10.0, 5].map { Reading(value: 7, timestamp: now.addingTimeInterval(-$0 * 60), trend: .notDetermined) }
        let preBolus = InsulinDose(kind: .bolus, units: 6, timestamp: now.addingTimeInterval(-45 * 60), insulinName: nil, deviceName: nil)
        let plan = Meal(timestamp: now.addingTimeInterval(15 * 60), carbsGrams: 60, summary: "Dinner", state: .planned)
        func run(_ meals: [Meal]) throws -> Forecast {
            try #require(forecast(
                readings: earlier + [latest], doses: [preBolus], meals: meals, therapy: therapy,
                thresholds: .standard, sensorActivation: nil, now: now
            ))
        }
        var settings = settings
        settings.predictedLowLead = 60 * 60
        func families(_ forecast: Forecast) -> [String] {
            forecastAlertConditions(forecast: forecast, latest: latest, now: now, thresholds: .standard, settings: settings).map(\.family)
        }

        let planned = try run([plan])
        let unplanned = try run([])
        #expect(planned.lowCrossing == nil)
        #expect(planned.eventual > unplanned.eventual + 5)
        #expect(families(planned) == [ForecastAlertFamily.low])
        #expect(planned.withoutUpcomingPlans?.points == unplanned.points)
        #expect(unplanned.withoutUpcomingPlans == nil)
        #expect(families(unplanned) == [ForecastAlertFamily.low])
    }

    @Test func anEarlyWarningKeepsItsStateWhileThereIsNoForecast() {
        var all = Settings.default
        all.alerts = settings
        let latest = Reading(value: 4.6, timestamp: now.addingTimeInterval(-60), trend: .falling)
        let headingLow = headingLow(from: 4.6, lowIn: 10)
        func decide(_ forecast: Forecast?, state: AlertState, at date: Date) -> AlertDecision {
            alertDecision(latest: latest, sensorActivation: nil, forecast: forecast, settings: all, state: state, now: date)
        }
        let warned = decide(headingLow, state: AlertState(), at: now)
        #expect(warned.notifications.map(\.family) == [ForecastAlertFamily.low])
        let withoutForecast = decide(nil, state: warned.state, at: now.addingTimeInterval(60))
        #expect(withoutForecast.notifications.isEmpty && withoutForecast.resolvedFamilies.isEmpty)
        #expect(withoutForecast.state == warned.state)
        #expect(decide(headingLow, state: withoutForecast.state, at: now.addingTimeInterval(120)).notifications.isEmpty)
    }

    @Test func staysOnPastTheLeadOnceWarned() {
        #expect(conditions(value: 4.6, lowIn: 40, alerting: [ForecastAlertFamily.low]).count == 1)
        #expect(conditions(value: 4.6, lowIn: 120, alerting: [ForecastAlertFamily.low]).isEmpty)
    }

    @Test func usesItsOwnThresholdWhenSet() {
        var settings = settings
        settings.predictedLowThreshold = 4.5
        let early = conditions(value: 6, lowIn: 40, settings: settings)
        #expect(early.first?.body.hasPrefix("Predicted below 4.5 in about") == true)
        #expect(conditions(value: 6, lowIn: 40).isEmpty)
    }

    private func decide(
        value: Double, forecast: Forecast?, state: AlertState, at minutes: Double, settings: AlertSettings? = nil
    ) -> AlertDecision {
        var all = Settings.default
        all.alerts = settings ?? self.settings
        let date = now.addingTimeInterval(minutes * 60)
        let latest = Reading(value: value, timestamp: date.addingTimeInterval(-60), trend: .falling)
        return alertDecision(latest: latest, sensorActivation: nil, forecast: forecast, settings: all, state: state, now: date)
    }

    @Test func headingLowFiresOnceForAnEpisodeAndAgainAfterItClears() {
        let warned = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20), state: AlertState(), at: 0)
        #expect(warned.notifications.map(\.title) == ["Heading low: 5.0 ↘"])
        let later = decide(value: 4.6, forecast: headingLow(from: 4.6, lowIn: 15, at: now + 2400), state: warned.state, at: 40)
        #expect(later.notifications.isEmpty && later.resolvedFamilies.isEmpty)

        let hovering = decide(value: 4.6, forecast: headingLow(from: 4.0, lowIn: nil, at: now + 3000), state: later.state, at: 50)
        #expect(hovering.notifications.isEmpty && hovering.resolvedFamilies.isEmpty)

        let recovered = decide(value: 6, forecast: headingLow(from: 6, lowIn: nil, at: now + 3060), state: hovering.state, at: 51)
        #expect(recovered.resolvedFamilies == [ForecastAlertFamily.low])
        let again = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20, at: now + 3120), state: recovered.state, at: 52)
        #expect(again.notifications.map(\.reason) == [.entered])
    }

    @Test func anEpisodeHeldThroughThinDataEndsAfterTwiceTheLead() {
        let warned = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20), state: AlertState(), at: 0)
        var state = warned.state
        for minute in stride(from: 1.0, through: 600, by: 1) {
            state = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20, at: now + minute * 60, hasRecentReadings: false), state: state, at: minute).state
        }
        let dip = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20, at: now + 601 * 60), state: state, at: 601)
        #expect(dip.notifications.map(\.reason) == [.entered])
    }

    @Test func aRaisedThresholdWarnsWhenGlucoseIsAlreadyUnderItAndFalling() {
        var raised = settings
        raised.predictedLowThreshold = 5.0
        let falling = decide(value: 4.8, forecast: headingLow(from: 4.8, lowIn: 20), state: AlertState(), at: 0, settings: raised)
        #expect(falling.notifications.first?.body == "Under 5.0 and predicted to keep falling. Check, and consider carbs.")
        let flat = decide(value: 4.8, forecast: headingLow(from: 4.8, lowIn: nil), state: AlertState(), at: 0, settings: raised)
        #expect(flat.notifications.isEmpty)
    }

    @Test func headingLowRepeatsOnlyWhenAskedTo() {
        var repeating = settings
        repeating.predictedLowRepeats = true
        let warned = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20), state: AlertState(), at: 0, settings: repeating)
        let repeated = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20, at: now + 1200), state: warned.state, at: 20, settings: repeating)
        #expect(repeated.notifications.map(\.title) == ["Still heading low: 5.0 ↘"])
    }

    @Test func headingLowWaitsForEnoughRecentReadings() {
        let thin = headingLow(from: 5, lowIn: 20, hasRecentReadings: false)
        let quiet = decide(value: 5, forecast: thin, state: AlertState(), at: 0)
        #expect(quiet.notifications.isEmpty)

        let warned = decide(value: 5, forecast: headingLow(from: 5, lowIn: 20), state: AlertState(), at: 0)
        let recovering = headingLow(from: 7, lowIn: nil, at: now + 60, hasRecentReadings: false)
        let held = decide(value: 7, forecast: recovering, state: warned.state, at: 1)
        #expect(held.resolvedFamilies.isEmpty && held.state == warned.state)
    }

    @Test func staleDataNeitherWarnsNorClears() {
        var all = Settings.default
        all.alerts = settings
        let stale = Reading(value: 5, timestamp: now.addingTimeInterval(-10 * 60), trend: .falling)
        let decision = alertDecision(
            latest: stale, sensorActivation: nil, forecast: headingLow(from: 5, lowIn: 20), settings: all, state: AlertState(), now: now
        )
        #expect(decision.notifications.isEmpty)
    }

    @Test func aRealLowWinsAndTheEpisodeIsNotWarnedAgainAfterIt() {
        let warned = decide(value: 4.4, forecast: headingLow(from: 4.4, lowIn: 10), state: AlertState(), at: 0)
        let low = decide(value: 3.7, forecast: headingLow(from: 3.7, lowIn: 10, at: now + 900), state: warned.state, at: 15)
        #expect(low.notifications.map(\.family) == [GlucoseAlertFamily.low])
        #expect(low.state.entries[ForecastAlertFamily.low] == warned.state.entries[ForecastAlertFamily.low])

        let back = decide(value: 4.0, forecast: headingLow(from: 4.0, lowIn: 10, at: now + 1500), state: low.state, at: 25)
        #expect(back.notifications.isEmpty)
        #expect(back.resolvedFamilies == [GlucoseAlertFamily.low])
    }

    @Test func aHeadingLowNeverHoldsBackTheLowAlert() {
        let low = decide(value: 3.7, forecast: headingLow(from: 3.7, lowIn: 10), state: AlertState(), at: 0)
        #expect(low.notifications.map(\.title) == ["Low: 3.7 ↘"])
    }

    @Test func warnsWhenAFallingTrendProjectsUnderTheThresholdWithinTheWindow() {
        func fallingFast(from value: Double, perMinute rate: Double, trendRate: Double? = nil) -> [AlertCondition] {
            let latest = Reading(value: value, timestamp: now, trend: .fallingQuickly)
            let forecast = Forecast(
                points: stride(from: 0.0, through: 60, by: 5).map { ForecastPoint(date: now.addingTimeInterval($0 * 60), value: value + rate * $0) },
                insulinOnBoard: 0,
                carbsOnBoard: 0,
                lowCrossing: nil,
                highCrossing: nil,
                trendRate: trendRate ?? rate
            )
            return forecastAlertConditions(forecast: forecast, latest: latest, now: now, thresholds: .standard, settings: settings)
                .filter { $0.family == ForecastAlertFamily.fallingFast }
        }
        let warning = fallingFast(from: 6, perMinute: -0.1)
        #expect(warning.first?.title == "Falling fast: projected under 4.5 within 20 min")
        #expect(fallingFast(from: 7, perMinute: -0.1).isEmpty)
        #expect(fallingFast(from: 6, perMinute: -0.1, trendRate: 0.02).isEmpty)
        #expect(fallingFast(from: 3.7, perMinute: -0.1).isEmpty)
    }
}

@Test func aForecastTrustsOnlyDenseRecentReadings() {
    let latest = Reading(value: 6, timestamp: Date(timeIntervalSince1970: 1_000_000), trend: .stable)
    func readings(minutesAgo: [Double]) -> [Reading] {
        minutesAgo.map { Reading(value: 6, timestamp: latest.timestamp.addingTimeInterval(-$0 * 60), trend: .stable) } + [latest]
    }
    #expect(hasRecentReadings(readings(minutesAgo: [5, 2.5]), latest: latest))
    #expect(!hasRecentReadings(readings(minutesAgo: [4, 2]), latest: latest))
    #expect(!hasRecentReadings(readings(minutesAgo: [5]), latest: latest))
    #expect(hasRecentReadings(readings(minutesAgo: [12, 6]), latest: latest))
    #expect(!hasRecentReadings(readings(minutesAgo: [13, 6]), latest: latest))
}

@Test func thePhoneLeavesAlertsToTheServerOnlyWhileItsStatusIsFreshAndListsThisDevice() throws {
    let payload = Data(#"{"state":"ok","checkedAt":"2026-12-02T03:00:00.123Z","devices":["0123456789abcdef"]}"#.utf8)
    let status = try JSONDecoder().decode(ServerAlertStatus.self, from: payload)
    let checked = Date(timeIntervalSince1970: 1_796_180_400.123)

    #expect(serverOwnsAlerts(status, deviceReference: "0123456789abcdef", now: checked.addingTimeInterval(19 * 60)))
    #expect(!serverOwnsAlerts(status, deviceReference: "0123456789abcdef", now: checked.addingTimeInterval(21 * 60)))
    #expect(!serverOwnsAlerts(status, deviceReference: "fedcba9876543210", now: checked))

    var failing = status
    failing.state = "failing"
    #expect(!serverOwnsAlerts(failing, deviceReference: "0123456789abcdef", now: checked))
}
