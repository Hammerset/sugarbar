import Foundation
import Testing

@testable import SugarbarCore

@Suite struct DailyAveragesTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(days: Double) -> Date { now.addingTimeInterval(-days * 86400) }
    private func bolus(_ units: Double, daysAgo: Double) -> InsulinDose {
        InsulinDose(kind: .bolus, units: units, timestamp: ago(days: daysAgo), insulinName: nil, deviceName: nil)
    }
    private func meal(_ grams: Double, daysAgo: Double) -> Meal {
        Meal(timestamp: ago(days: daysAgo), carbsGrams: grams, summary: "")
    }
    private func reading(_ value: Double, daysAgo: Double) -> Reading {
        Reading(value: value, timestamp: ago(days: daysAgo), trend: .notDetermined)
    }

    @Test func daysWithoutEntriesAreLeftOutOfTheAverage() {
        let averages = dailyAverages(
            readings: [reading(6, daysAgo: 0.5), reading(8, daysAgo: 2.5)],
            doses: [bolus(4, daysAgo: 0.2), bolus(6, daysAgo: 0.6), bolus(8, daysAgo: 2.5), bolus(99, daysAgo: 7.5)],
            meals: [meal(60, daysAgo: 0.5), meal(40, daysAgo: 0.7)],
            in: ago(days: 7)...now
        )
        #expect(averages.days == 7)
        #expect(averages.insulinDays == 2)
        #expect(averages.bolusPerDay == 9)
        #expect(averages.carbDays == 1)
        #expect(averages.carbsPerDay == 100)
        #expect(averages.averageGlucose == 7)
    }

    @Test func ninetyDaysSplitIntoThreeBlocksOldestFirst() {
        let blocks = dailyAverageBlocks(
            readings: [],
            doses: [bolus(10, daysAgo: 75), bolus(20, daysAgo: 45), bolus(30, daysAgo: 30), bolus(40, daysAgo: 1)],
            meals: [],
            in: ago(days: 90)...now
        )
        #expect(blocks.map(\.days) == [30, 30, 30])
        #expect(blocks.map(\.bolusPerDay) == [10, 20, 35])
        #expect(blocks.map(\.carbsPerDay) == [nil, nil, nil])
    }
}
