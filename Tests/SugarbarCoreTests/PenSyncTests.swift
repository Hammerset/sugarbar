import Foundation
import Testing
@testable import SugarbarCore

@MainActor
struct PenSyncTests {
    private let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    private let server = FakeSyncServer()

    private func device() -> SimulatedDevice { SimulatedDevice(server: server, clock: clock) }

    private func reading(_ entries: [(Int, Double)]) -> PenReading {
        let penClock = 5_000_000 + Int(clock.now.timeIntervalSince1970) - 1_800_000_000
        return PenReading(
            serial: "TEST01", model: "NovoPen", penClock: penClock, readAt: clock.now,
            entries: entries.map { PenLogEntry(penTime: 5_000_000 + $0.0, units: $0.1) }, isComplete: true
        )
    }

    private func scan(_ device: SimulatedDevice, _ entries: [(Int, Double)]) {
        let reading = reading(entries)
        if let pen = device.history.pen(serial: "TEST01") {
            device.history.commit(device.history.penImport(of: reading, pen: pen))
        } else {
            let pen = Pen(reading: reading, name: "Pen", kind: .bolus, insulinName: "Fiasp", importDays: 14, now: clock.now)
            device.history.commit(device.history.penImport(of: reading, pen: pen, isFirstScan: true))
        }
    }

    private func counted(_ device: SimulatedDevice) -> [Double] {
        device.history.doses(in: clock.now.addingTimeInterval(-86400)...clock.now).map(\.units)
    }

    @Test func aScanReachesOtherDevicesWithWhatIsLeftOutAndThePensSettings() async throws {
        let phone = device(), mac = device()
        scan(phone, [(-100, 10), (-105, 2)])
        #expect(counted(phone) == [10])
        try await phone.sync()
        try await mac.sync()
        #expect(counted(mac) == [10])
        #expect(mac.history.allDoses() == phone.history.allDoses())
        #expect(mac.history.pens() == phone.history.pens())
        #expect(server.storedDoses.isEmpty)
        #expect(phone.engine.status.pendingCount == 0)
    }

    @Test func bothPhonesScanningTheSamePenCountEachDoseOnce() async throws {
        let first = device(), second = device()
        scan(first, [(-100, 10)])
        scan(second, [(-100, 10)])
        try await first.sync()
        try await second.sync()
        try await first.sync()
        #expect(first.history.allDoses().count == 1)
        #expect(first.history.allDoses() == second.history.allDoses())
    }

    @Test func aChoiceBeatsAnotherPhonesLaterScan() async throws {
        let first = device(), second = device()
        scan(first, [(-100, 10), (-105, 2)])
        first.history.setLeftOut(false, scannedDoseId: first.history.scannedDoses().last!.id, now: clock.now)
        try await first.sync()
        clock.now += 60
        scan(second, [(-100, 10), (-105, 2)])
        try await second.sync()
        clock.now += 60
        for device in [first, second, first, second] { try await device.sync() }
        #expect(counted(first) == [2, 10])
        #expect(counted(second) == [2, 10])
    }

    @Test func anOlderServerHoldsBackOnlyThePens() async throws {
        server.unknownKinds = ["penDose", "pen"]
        let phone = device()
        let meal = Meal(timestamp: clock.now, carbsGrams: 40, summary: "pasta")
        scan(phone, [(-100, 10)])
        phone.meals.upsert(meal)
        try await phone.sync()
        #expect(server.record(kind: "meal", id: meal.id.uuidString) != nil)
        #expect(phone.engine.status.serverLacksPens)
        #expect(phone.engine.status.pendingCount == 2)
        #expect(phone.engine.status.lastError == nil)
        #expect(counted(phone) == [10])

        server.unknownKinds = []
        try await phone.sync()
        #expect(!phone.engine.status.serverLacksPens)
        #expect(phone.engine.status.pendingCount == 0)
        #expect(server.record(kind: "pen", id: "TEST01") != nil)
    }

    @Test func aWipedPhoneGetsItsPensAndDosesBack() async throws {
        let phone = device()
        scan(phone, [(-100, 10), (-105, 2)])
        try await phone.sync()
        let new = device()
        try await new.sync()
        #expect(new.history.pens() == phone.history.pens())
        scan(new, [(-100, 10), (-105, 2)])
        #expect(counted(new) == [10])
    }
}

struct PenCoverageTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func pen(kind: InsulinKind = .bolus, scannedHoursAgo: Double, brokeOffHoursAgo: Double? = nil) -> Pen {
        Pen(serial: "TEST01", name: "Pen", kind: kind, insulinName: nil, settingsChangedAt: now, epoch: 0, importFrom: 0, completeThrough: 1, lastClock: 1,
            lastReadAt: now.addingTimeInterval(-(brokeOffHoursAgo ?? scannedHoursAgo) * 3600), lastReadWasIncomplete: brokeOffHoursAgo != nil,
            lastCompleteReadAt: now.addingTimeInterval(-scannedHoursAgo * 3600))
    }

    @Test func aRecentScanVouchesForTheDosesEvenWithoutNewOnes() {
        #expect(doseCoverage([], pens: [pen(scannedHoursAgo: 1)], now: now) == DoseCoverage(newestPenDose: nil, lastScan: now.addingTimeInterval(-3600), mayBeMissingDoses: false))
        #expect(doseCoverage([], pens: [pen(scannedHoursAgo: 7)], now: now).mayBeMissingDoses)
        #expect(doseCoverage([], pens: [pen(kind: .basal, scannedHoursAgo: 1)], now: now).mayBeMissingDoses)
        #expect(doseCoverage([], pens: [pen(scannedHoursAgo: 2, brokeOffHoursAgo: 1)], now: now).mayBeMissingDoses)
    }
}
