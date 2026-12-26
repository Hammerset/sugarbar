import Foundation
import Testing

@testable import SugarbarCore

@Suite struct InsulinActivityTests {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)
    private let therapy = TherapySettings.default

    private func dose(_ units: Double, hoursAgo: Double, kind: InsulinKind = .bolus) -> InsulinDose {
        InsulinDose(kind: kind, units: units, timestamp: now.addingTimeInterval(-hoursAgo * 3600), insulinName: nil, deviceName: nil)
    }

    private func run(_ doses: [InsulinDose], hoursBack: Double = 4, hoursAhead: Double = 3) -> [InsulinActivityPoint] {
        insulinActivity(
            doses: doses,
            therapy: therapy,
            over: now.addingTimeInterval(-hoursBack * 3600)...now.addingTimeInterval(hoursAhead * 3600)
        )
    }

    @Test func areaUnderTheCurveIsTheDose() {
        let points = run([dose(5, hoursAgo: 1)], hoursBack: 2, hoursAhead: 6)
        let area = zip(points, points.dropFirst()).reduce(0) { total, pair in
            total + (pair.0.unitsPerHour + pair.1.unitsPerHour) / 2 * pair.1.date.timeIntervalSince(pair.0.date) / 3600
        }
        #expect(abs(area - 5) < 0.02)
    }

    @Test func peaksAtTheInsulinPeakAndIsZeroBeforeTheDose() throws {
        let points = run([dose(5, hoursAgo: 1)])
        let top = try #require(points.max { $0.unitsPerHour < $1.unitsPerHour })
        #expect(abs(top.date.timeIntervalSince(now.addingTimeInterval(-3600)) - therapy.insulinPeak) <= forecastStep)
        #expect(points.filter { $0.date < now.addingTimeInterval(-3600) }.allSatisfy { $0.unitsPerHour == 0 })
    }

    @Test func overlappingBolusesAddUp() {
        let first = run([dose(3, hoursAgo: 2)])
        let second = run([dose(2, hoursAgo: 1)])
        let both = run([dose(3, hoursAgo: 2), dose(2, hoursAgo: 1)])
        #expect(both.indices.allSatisfy { abs(both[$0].unitsPerHour - first[$0].unitsPerHour - second[$0].unitsPerHour) < 1e-9 })
    }

    @Test func basalAndFinishedBolusesDrawNothing() {
        #expect(run([dose(20, hoursAgo: 1, kind: .basal), dose(5, hoursAgo: 11)]).isEmpty)
        #expect(run([]).isEmpty)
    }

    @Test func coversTheIntervalToItsEnd() {
        let points = run([dose(5, hoursAgo: 1)], hoursBack: 1.01)
        #expect(points.first?.date == now.addingTimeInterval(-1.01 * 3600))
        #expect(points.last?.date == now.addingTimeInterval(3 * 3600))
    }

    @Test func historyCountsABolusFromBeforeTheWindowButNoneAheadOfNow() throws {
        let store = InMemoryHistoryStore()
        store.append(doses: [dose(4, hoursAgo: 6), dose(9, hoursAgo: -1)])
        let start = now.addingTimeInterval(-4 * 3600)
        let end = now.addingTimeInterval(3 * 3600)
        let points = insulinActivityFromHistory(store, therapy: therapy, from: start, to: end, now: now)
        #expect(try #require(points.first).unitsPerHour > 0)
        #expect(points.filter { $0.date >= now }.allSatisfy { $0.unitsPerHour == 0 })
    }
}
