import Foundation
import enum SugarbarCore.LiveActivityLifetime
import func SugarbarCore.lockScreenState
import struct SugarbarCore.Forecast
import struct SugarbarCore.ForecastPoint
import struct SugarbarCore.LockScreenState
import struct SugarbarCore.Reading
import struct SugarbarCore.Settings
import Testing
@testable import SugarbarServer

private let now = Date(timeIntervalSince1970: 1_790_000_000)

private func state(_ value: Double = 6, age: TimeInterval = 0) -> LockScreenState {
    let end = now.addingTimeInterval(-age)
    let readings = stride(from: 0.0, through: 4 * 3600, by: 60).map {
        SugarbarCore.Reading(value: value, timestamp: end.addingTimeInterval(-$0), trend: .stable)
    }
    let points = (0...36).map { ForecastPoint(date: end.addingTimeInterval(Double($0) * 300), value: 22.2, lower: 21.1, upper: 23.3) }
    let forecast = Forecast(points: points, insulinOnBoard: 12.34, carbsOnBoard: 123.4, lowCrossing: nil, highCrossing: nil)
    return lockScreenState(readings: readings, sensorActivation: nil, forecast: forecast, settings: .default, now: now)
}

private func running(for age: TimeInterval) -> LiveActivityRow {
    var row = LiveActivityRow(deviceId: "d", environment: .development)
    row.startToken = "start"
    row.updateToken = "update"
    row.startedAt = now.addingTimeInterval(-age)
    row.sentFingerprint = "before"
    row.sentLook = "inRange"
    row.urgentAt = now.addingTimeInterval(-60)
    return row
}

private func plan(_ row: LiveActivityRow, _ state: LockScreenState = state(), fingerprint: String = "new") -> LiveActivityPlan {
    LiveActivityPlan(row: row, state: state, fingerprint: fingerprint, now: now)
}

@Suite struct LiveActivityPlanTests {
    @Test func aNewReadingGoesOutAtLowPriorityUntilAnUrgentOneIsDue() {
        var row = running(for: 3600)
        #expect(plan(row).send == .update(urgent: false))
        row.urgentAt = now.addingTimeInterval(-180)
        #expect(plan(row).send == .update(urgent: true))
        row.frequentUpdates = false
        #expect(plan(row).send == .update(urgent: false))
        #expect(plan(row, fingerprint: "before").send == nil)
    }

    @Test func enteringAnotherBandOrGoingStaleIsUrgent() {
        #expect(plan(running(for: 3600), state(3.5)).send == .update(urgent: true))
        #expect(plan(running(for: 3600), state(age: 400)).send == .update(urgent: true))
    }

    @Test func theNextOneStartsBeforeIOSEndsThisOneAndOnlyOnce() {
        var row = running(for: LiveActivityLifetime.renewAfter - 60)
        #expect(!plan(row).starts)
        row = running(for: LiveActivityLifetime.renewAfter)
        #expect(plan(row).starts)
        #expect(plan(row).send == .update(urgent: false))
        row.startSentAt = now.addingTimeInterval(-3000)
        #expect(!plan(row).starts)
    }

    @Test func withoutARenewalTheOldOneIsTakenDownBeforeIOSFreezesIt() {
        var row = running(for: LiveActivityLifetime.endAfter)
        row.startSentAt = now.addingTimeInterval(-1500)
        #expect(plan(row).send == .end)
        #expect(LiveActivityLifetime.endAfter < LiveActivityLifetime.maximum)
    }

    @Test func noneIsStartedAfterASwipeOrWithoutFreshGlucose() {
        var row = LiveActivityRow(deviceId: "d", environment: .development)
        row.startToken = "start"
        #expect(plan(row).starts)
        #expect(!plan(row, state(age: 400)).starts)
        #expect(!plan(row, lockScreenState(readings: [], sensorActivation: nil, forecast: nil, settings: .default, now: now)).starts)
        row.mayStart = false
        #expect(!plan(row).starts)
    }
}

@Suite struct LiveActivityPushTests {
    private func object(_ push: LiveActivityPush) throws -> [String: Any] {
        let data = try push.payload()
        #expect(data.count < LiveActivityPush.maximumBytes / 2)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(object["aps"] as? [String: Any])
    }

    private func push(_ event: LiveActivityPush.Event) -> LiveActivityPush {
        let state = state()
        return LiveActivityPush(event: event, state: state, staleDate: state.changesAt(after: now), sentAt: now, expires: now, isUrgent: true)
    }

    @Test func anUpdateCarriesTheStateAndTheMomentItTurnsStale() throws {
        let aps = try object(push(.update))
        #expect(aps["event"] as? String == "update")
        #expect(aps["timestamp"] as? Int == 1_790_000_000)
        #expect(aps["stale-date"] as? Int == 1_790_000_301)
        #expect(aps["alert"] == nil)
        let content = try JSONSerialization.data(withJSONObject: try #require(aps["content-state"]))
        #expect(try JSONDecoder().decode(LockScreenState.self, from: content) == state())
    }

    @Test func aStartNamesTheAttributesAsksForATokenAndAlertsWithoutSoundOrNumber() throws {
        let aps = try object(push(.start(startedAt: now)))
        #expect(aps["event"] as? String == "start")
        #expect(aps["attributes-type"] as? String == "GlucoseActivityAttributes")
        #expect(aps["attributes"] as? [String: Int] == ["startedAt": 1_790_000_000])
        #expect(aps["input-push-token"] as? Int == 1)
        let alert = try #require(aps["alert"] as? [String: String])
        #expect(Set(alert.keys) == ["title", "body"])
    }

    @Test func anEndRemovesItAtOnce() throws {
        #expect(try object(push(.end))["dismissal-date"] as? Int == 1_789_999_999)
    }
}
