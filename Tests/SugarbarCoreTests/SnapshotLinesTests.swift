import Foundation
import Testing

@testable import SugarbarCore

private let oslo = TimeZone(identifier: "Europe/Oslo")!
// Thu 2026-11-12 14:07 in Oslo (UTC+1).
private let now = Date(timeIntervalSince1970: 1_794_488_820)

/// 14 days of 1-minute Readings on a daily sine with a dip below low around 03:00,
/// three boluses and a basal per day, and two logged meals per day.
func syntheticHistory(days: Int, now: Date) -> (readings: [Reading], doses: [InsulinDose], meals: [Meal]) {
    let start = now.addingTimeInterval(-Double(days) * 86400)
    var readings: [Reading] = []
    var minute = 0.0
    while start.addingTimeInterval(minute * 60) <= now {
        let date = start.addingTimeInterval(minute * 60)
        let hourOfDay = (date.timeIntervalSince1970 + 3600).truncatingRemainder(dividingBy: 86400) / 3600
        let value = 7.5 + 3.5 * sin((hourOfDay - 9) / 24 * 2 * .pi) - (abs(hourOfDay - 3) < 0.4 ? 1.2 : 0)
        readings.append(Reading(value: value, timestamp: date, trend: .stable))
        minute += 1
    }
    var doses: [InsulinDose] = []
    var meals: [Meal] = []
    var day = start
    while day <= now {
        let midnight = day.addingTimeInterval(-((day.timeIntervalSince1970 + 3600).truncatingRemainder(dividingBy: 86400)))
        for (hour, units) in [(7.5, 4.0), (12.0, 6.0), (18.5, 5.5)] {
            doses.append(InsulinDose(kind: .bolus, units: units, timestamp: midnight.addingTimeInterval(hour * 3600), insulinName: "NovoRapid", deviceName: "NovoPen 6"))
        }
        doses.append(InsulinDose(kind: .basal, units: 18, timestamp: midnight.addingTimeInterval(22 * 3600), insulinName: "Tresiba", deviceName: nil))
        meals.append(Meal(timestamp: midnight.addingTimeInterval(7.6 * 3600), carbsGrams: 45, summary: "Oatmeal with berries"))
        meals.append(Meal(timestamp: midnight.addingTimeInterval(12.1 * 3600), carbsGrams: 62, summary: "Spaghetti bolognese,\nlarge plate"))
        day = day.addingTimeInterval(86400)
    }
    doses.append(.manual(kind: .bolus, units: 2, timestamp: now.addingTimeInterval(-30 * 60), insulinName: nil))
    return (readings, doses, meals)
}

@Suite struct LowEpisodeTests {
    @Test func lowEpisodesMergeShortGaps() {
        let base = Date(timeIntervalSince1970: 0)
        func reading(_ minutes: Double, _ value: Double) -> Reading {
            Reading(value: value, timestamp: base.addingTimeInterval(minutes * 60), trend: .stable)
        }
        let readings = [reading(0, 4.5), reading(5, 3.6), reading(15, 3.2), reading(25, 4.1), reading(30, 3.8), reading(60, 3.7)]
        let episodes = lowEpisodes(readings, below: 3.9)
        #expect(episodes.count == 2)
        #expect(episodes[0].start == base.addingTimeInterval(300))
        #expect(episodes[0].end == base.addingTimeInterval(1800))
        #expect(episodes[0].nadir.value == 3.2)
    }
}
