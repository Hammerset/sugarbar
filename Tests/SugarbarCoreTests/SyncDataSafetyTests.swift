import Foundation
import Testing

@testable import SugarbarCore

/// Lets a write from elsewhere land in the middle of the engine storing a download.
private final class InterleavedHistoryStore: HistoryStore, @unchecked Sendable {
    let base = InMemoryHistoryStore()
    var beforeNextReadings: (() -> Void)?
    var beforeNextDoses: (() -> Void)?

    func append(readings: [Reading]) -> Int {
        let hook = beforeNextReadings
        beforeNextReadings = nil
        hook?()
        return base.append(readings: readings)
    }

    func append(doses: [InsulinDose]) -> Int {
        let hook = beforeNextDoses
        beforeNextDoses = nil
        hook?()
        return base.append(doses: doses)
    }

    func readings(in interval: ClosedRange<Date>) -> [Reading] { base.readings(in: interval) }
    func doses(in interval: ClosedRange<Date>) -> [InsulinDose] { base.doses(in: interval) }
    func delete(dose: InsulinDose) { base.delete(dose: dose) }
    func allDoses() -> [InsulinDose] { base.allDoses() }
    func doseDeletions() -> [DoseDeletion] { base.doseDeletions() }
    func earliestReadingDate() -> Date? { base.earliestReadingDate() }
    func glookoCursor() -> Date? { base.glookoCursor() }
    func setGlookoCursor(_ date: Date) { base.setGlookoCursor(date) }
    func lastGlookoReread() -> Date? { base.lastGlookoReread() }
    func setLastGlookoReread(_ date: Date) { base.setLastGlookoReread(date) }
    func glookoEchoes() -> Set<GlookoEcho> { base.glookoEchoes() }
    func setGlookoEchoes(_ echoes: Set<GlookoEcho>) { base.setGlookoEchoes(echoes) }
    func glookoZones() -> GlookoZones { base.glookoZones() }
    func updateGlookoZones(_ change: (inout GlookoZones) -> Void) -> GlookoZones { base.updateGlookoZones(change) }
}

@MainActor
@Suite struct SyncDataSafetyTests {
    private let clock = TestClock(Date(timeIntervalSince1970: 1_790_000_000))
    private let server = FakeSyncServer()

    private func device() -> SimulatedDevice { SimulatedDevice(server: server, clock: clock) }

    private func meal(_ summary: String) -> Meal {
        Meal(timestamp: clock.now.addingTimeInterval(-1800), carbsGrams: 40, summary: summary)
    }

    private func manualDose(minutesAgo: Double) -> InsulinDose {
        .manual(kind: .bolus, units: 4, timestamp: clock.now.addingTimeInterval(-minutesAgo * 60), insulinName: "Fiasp")
    }

    private func penDose(minutesAgo: Double) -> InsulinDose {
        InsulinDose(kind: .bolus, units: 5, timestamp: clock.now.addingTimeInterval(-minutesAgo * 60), insulinName: "Fiasp", deviceName: "NovoPen 6")
    }

    private func isDeletedOnServer(_ kind: String, _ id: String) -> Bool? {
        server.record(kind: kind, id: id)?.deleted
    }

    @Test func wipedStoresDeleteNothingAndAreRefilledFromTheServer() async throws {
        let phone = device()
        let mac = device()
        let pasta = meal("pasta")
        let dose = manualDose(minutesAgo: 10)
        var settings = Settings.default
        settings.therapy.insulinSensitivity = 2.5
        settings.therapy.carbRatio = 9
        phone.meals.upsert(pasta)
        phone.history.append(doses: [dose])
        phone.settings.save(settings)
        try await phone.sync()
        try await mac.sync()
        #expect(mac.settings.load().therapy == settings.therapy)

        clock.advance(60)
        mac.meals = InMemoryMealStore()
        mac.history = InMemoryHistoryStore()
        mac.settings = InMemorySettingsStore()
        mac.relaunch()
        try await mac.sync()

        #expect(isDeletedOnServer("meal", pasta.id.uuidString) == false)
        #expect(isDeletedOnServer("manualDose", dose.id) == false)
        #expect(try server.record(kind: "therapy", id: "default")?.payload?.decode(TherapySettings.self) == settings.therapy)
        #expect(mac.meals.load() == [pasta])
        #expect(mac.history.allDoses() == [dose])
        #expect(mac.settings.load().therapy == settings.therapy)

        try await phone.sync()
        #expect(phone.meals.load() == [pasta])
        #expect(phone.history.allDoses() == [dose])
        #expect(phone.settings.load().therapy == settings.therapy)
    }

    @Test func aSettingsSectionTheUserPutBackToDefaultsStillSyncs() async throws {
        let phone = device()
        let mac = device()
        var settings = Settings.default
        settings.therapy.carbRatio = 9
        phone.settings.save(settings)
        try await phone.sync()
        try await mac.sync()

        clock.advance(60)
        mac.settings.save(.default)
        try await mac.sync()
        try await phone.sync()

        #expect(phone.settings.load().therapy == TherapySettings.default)
    }

    @Test func aMealThatDoesNotDecodeHidesNoOtherMealAndIsNeitherDeletedNorOverwritten() async throws {
        let suite = "sugarbar.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = device()
        phone.meals = UserDefaultsMealStore(defaults: defaults)
        phone.relaunch()
        let pasta = meal("pasta")
        let soup = meal("soup")
        phone.meals.upsert(pasta)
        phone.meals.upsert(soup)
        try await phone.sync()

        var stored = try JSONDecoder().decode([JSONValue].self, from: defaults.data(forKey: "shared.meals")!)
        let broken = stored.firstIndex { $0 == (try? JSONValue(encoding: soup)) }!
        guard case var .object(fields) = stored[broken] else { return }
        fields["carbsGrams"] = .string("lots")
        stored[broken] = .object(fields)
        defaults.set(try JSONEncoder().encode(stored), forKey: "shared.meals")
        #expect(phone.meals.load() == [pasta])

        clock.advance(60)
        let toast = meal("toast")
        phone.meals.upsert(toast)
        phone.meals.delete(id: pasta.id)
        try await phone.sync()

        #expect(isDeletedOnServer("meal", soup.id.uuidString) == false)
        #expect(isDeletedOnServer("meal", pasta.id.uuidString) == true)
        #expect(isDeletedOnServer("meal", toast.id.uuidString) == false)
        // The server's copy of the unreadable Meal replaces it.
        #expect(phone.meals.load().sorted { $0.summary < $1.summary } == [soup, toast])
        #expect(phone.meals.deletedIds().isEmpty)
    }

    @Test func anUnreadableMealIsWrittenBackUntouched() throws {
        let suite = "sugarbar.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsMealStore(defaults: defaults)
        let fromANewerVersion = JSONValue.object(["id": .string(UUID().uuidString), "carbs": .number(30)])
        defaults.set(try JSONEncoder().encode([fromANewerVersion]), forKey: "shared.meals")

        store.upsert(meal("pasta"))

        let stored = try JSONDecoder().decode([JSONValue].self, from: defaults.data(forKey: "shared.meals")!)
        #expect(stored.contains(fromANewerVersion))
        #expect(store.load().map(\.summary) == ["pasta"])
    }

    @Test func aTornDoseLineLosesNeitherItsDoseNorTheNextOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "sugarbar-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = device()
        phone.history = FileHistoryStore(directory: directory)
        phone.relaunch()
        let first = manualDose(minutesAgo: 30)
        let torn = manualDose(minutesAgo: 20)
        phone.history.append(doses: [first, torn])
        try await phone.sync()

        let file = directory.appending(path: "doses-\(MonthKey(torn.timestamp)).jsonl")
        let whole = try Data(contentsOf: file)
        try whole.dropLast(20).write(to: file)
        phone.history = FileHistoryStore(directory: directory)
        phone.relaunch()
        #expect(phone.history.allDoses() == [first])

        clock.advance(60)
        let next = manualDose(minutesAgo: 1)
        phone.history.append(doses: [next])
        #expect(FileHistoryStore(directory: directory).allDoses() == [first, next])
        try await phone.sync()

        #expect(isDeletedOnServer("manualDose", torn.id) == false)
        #expect(isDeletedOnServer("manualDose", next.id) == false)
        #expect(FileHistoryStore(directory: directory).allDoses() == [first, torn, next])
    }

    @Test func historyWrittenWhileADownloadIsStoredIsStillUploaded() async throws {
        let phone = device()
        let mac = device()
        let history = InterleavedHistoryStore()
        mac.history = history
        mac.relaunch()
        phone.history.append(readings: [Reading(value: 6, timestamp: clock.now.addingTimeInterval(-3600), trend: .stable)])
        phone.history.append(doses: [penDose(minutesAgo: 60)])
        try await phone.sync()
        try await mac.sync()

        clock.advance(600)
        phone.history.append(readings: [Reading(value: 7, timestamp: clock.now.addingTimeInterval(-300), trend: .stable)])
        try await phone.sync()
        let fromGlooko = Reading(value: 8, timestamp: clock.now, trend: .stable)
        history.beforeNextReadings = { history.base.append(readings: [fromGlooko]) }
        try await mac.sync()
        try await mac.sync()
        #expect(server.storedReadings.contains(WireReading(fromGlooko)))

        clock.advance(600)
        phone.history.append(doses: [penDose(minutesAgo: 5)])
        try await phone.sync()
        let pen = penDose(minutesAgo: 2)
        history.beforeNextDoses = { history.base.append(doses: [pen]) }
        try await mac.sync()
        #expect(server.storedDoses.contains { $0.id == pen.id })
    }

    @Test func aCursorAheadOfARebuiltServerStartsOverFromZero() async throws {
        let phone = device()
        let mac = device()
        let pasta = meal("pasta")
        phone.meals.upsert(pasta)
        try await phone.sync()
        for carbs in [50.0, 60, 70] {
            clock.advance(60)
            phone.meals.upsert(Meal(id: pasta.id, timestamp: pasta.timestamp, carbsGrams: carbs, summary: "pasta"))
            try await phone.sync()
        }
        try await mac.sync()

        server.rebuild()
        let fresh = device()
        let soup = meal("soup")
        fresh.meals.upsert(soup)
        try await fresh.sync()
        try await mac.sync()

        #expect(mac.meals.load().contains(soup))
    }
}
