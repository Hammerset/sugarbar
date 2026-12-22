import Foundation
import Testing

@testable import SugarbarCore

/// The Sync Server's settings are the ones that count, and nothing a person entered is dropped silently.
@MainActor
@Suite struct SettingsSyncTests {
    private let clock = TestClock(Date(timeIntervalSince1970: 1_790_000_000))
    private let server = FakeSyncServer()
    private let first = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)

    private func device() -> SimulatedDevice { SimulatedDevice(server: server, clock: clock) }

    private func change(_ device: SimulatedDevice, _ change: (inout Settings) -> Void) {
        var settings = device.settings.load()
        change(&settings)
        device.settings.save(settings)
        device.engine.recordLocalChanges()
    }

    private func setTherapy(_ device: SimulatedDevice, sensitivity: Double = 2.5, ratio: Double = 10) {
        change(device) { $0 = $0.editingTherapy(TherapySettings(insulinSensitivity: sensitivity, carbRatio: ratio), at: clock.now) }
    }

    /// Two devices in step, an hour ago.
    private func pair() async throws -> (SimulatedDevice, SimulatedDevice) {
        let (phone, mac) = (device(), device())
        setTherapy(phone)
        change(phone) { $0.dosing.maxSingleDose = 6 }
        try await phone.sync()
        try await mac.sync()
        clock.advance(3600)
        return (phone, mac)
    }

    private func ratioOnServer() throws -> Double? {
        try server.record(kind: "therapy", id: "default")?.payload?.decode(TherapySettings.self).carbRatio
    }

    // MARK: Conflicts

    @Test func aStaleEditDoesNotOverwriteNewerTherapy() async throws {
        let (phone, mac) = try await pair()
        setTherapy(phone, sensitivity: 2.0)
        try await phone.sync()
        clock.advance(600)
        setTherapy(mac, ratio: 12)
        try await mac.sync()
        try await phone.sync()

        #expect(phone.settings.load().therapy.insulinSensitivity == 2.0)
        #expect(try ratioOnServer() == 10)
        #expect(mac.settings.load().therapy.carbRatio == 12)
        let conflict = try #require(mac.engine.status.conflicts.first)
        #expect(conflict.kind == .therapy)
        #expect(conflict.differences(from: mac.settings.load()) == [
            SettingsDifference(name: "Insulin sensitivity", device: "1 u per 2.5 mmol/L", server: "1 u per 2 mmol/L"),
            SettingsDifference(name: "Carb ratio", device: "1 u per 12 g", server: "1 u per 10 g"),
        ])
        // Both changes are in the Change Log on both devices, whatever is picked.
        for device in [phone, mac] {
            #expect(Set(device.settings.load().therapyLearning.changes.compactMap(\.new)).isSuperset(of: [2.0, 12]))
        }
    }

    @Test(arguments: [SettingsChoice.thisDevice, .server])
    func thePickReachesEveryDevice(_ choice: SettingsChoice) async throws {
        let (phone, mac) = try await pair()
        setTherapy(phone, sensitivity: 2.0)
        try await phone.sync()
        clock.advance(600)
        setTherapy(mac, ratio: 12)
        try await mac.sync()
        clock.advance(60)
        mac.engine.resolveConflict(.therapy, keeping: choice)
        try await mac.sync()
        try await phone.sync()

        let expected = choice == .server ? TherapySettings(insulinSensitivity: 2.0, carbRatio: 10) : TherapySettings(insulinSensitivity: 2.5, carbRatio: 12)
        for device in [phone, mac] {
            let settings = device.settings.load()
            #expect(settings.therapy == expected)
            #expect(device.engine.status.conflicts.isEmpty && device.engine.status.pendingCount == 0)
            #expect(settings.therapyLearning.versions.max { $0.date < $1.date }?.therapy == expected)
            #expect(settings.therapyLearning.versions.contains { $0.therapy.insulinSensitivity == 2.0 && $0.therapy.carbRatio == 10 })
            #expect(settings.therapyLearning.versions.contains { $0.therapy.carbRatio == 12 })
            #expect(settings.therapyLearning.versions.filter(\.isBaseline).count == 1)
        }
    }

    @Test func aConflictWaitsAcrossLaunchesAndHoldsNothingElseBack() async throws {
        let (phone, mac) = try await pair()
        setTherapy(phone, ratio: 8)
        try await phone.sync()
        setTherapy(mac, ratio: 12)
        try await mac.sync()
        mac.relaunch()
        #expect(mac.engine.status.conflicts.map(\.kind) == [.therapy])
        let meal = Meal(timestamp: clock.now, carbsGrams: 30, summary: "toast")
        mac.meals.upsert(meal)
        let before = server.requests.count
        try await mac.sync()
        #expect(server.requests.count - before < 8)
        #expect(server.record(kind: "meal", id: meal.id.uuidString) != nil)
        #expect(try ratioOnServer() == 8)
        // The other device moves on meanwhile: what is offered is the newest.
        clock.advance(60)
        setTherapy(phone, ratio: 9)
        try await phone.sync()
        try await mac.sync()
        #expect(mac.engine.status.conflicts.first?.differences(from: mac.settings.load())?.first?.server == "1 u per 9 g")
    }

    @Test func aConflictEndsByItselfWhenBothAgree() async throws {
        let (phone, mac) = try await pair()
        setTherapy(phone, ratio: 8)
        try await phone.sync()
        setTherapy(mac, ratio: 12)
        try await mac.sync()
        clock.advance(60)
        setTherapy(phone, ratio: 12)
        try await phone.sync()
        try await mac.sync()
        #expect(mac.engine.status.conflicts.isEmpty)
        #expect(mac.engine.status.pendingCount == 0)
        clock.advance(60)
        setTherapy(mac, ratio: 11)
        try await mac.sync()
        #expect(try ratioOnServer() == 11)
    }

    @Test func aDeviceWithAFastClockDoesNotWinByIt() async throws {
        let (phone, mac) = try await pair()
        clock.advance(240)
        setTherapy(mac, ratio: 12)
        clock.advance(-180)
        setTherapy(phone, ratio: 8)
        try await phone.sync()
        try await mac.sync()
        #expect(try ratioOnServer() == 8)
        #expect(!mac.engine.status.conflicts.isEmpty)
    }

    @Test func aChangeMadeElsewhereWhileTheRequestIsOutIsNoticed() async throws {
        let (phone, mac) = try await pair()
        server.duringNextSync = { await MainActor.run { self.setTherapy(mac, ratio: 12) } }
        setTherapy(phone, ratio: 8)
        try await mac.sync()
        try await phone.sync()
        try await mac.sync()
        #expect(try ratioOnServer() != nil)
        #expect(phone.engine.status.conflicts.count + mac.engine.status.conflicts.count == 1)
    }

    // MARK: Offline edits

    @Test func anOfflineEditIsUsedShownAsWaitingAndSentLater() async throws {
        let (phone, mac) = try await pair()
        server.isOffline = true
        setTherapy(phone, ratio: 8)
        await #expect(throws: (any Error).self) { try await phone.sync() }
        #expect(phone.settings.load().therapy.carbRatio == 8)
        #expect(phone.engine.status.pendingSettings.contains(.therapy))
        clock.advance(60)
        setTherapy(phone, ratio: 9)
        server.isOffline = false
        try await phone.sync()
        try await mac.sync()
        #expect(mac.settings.load().therapy.carbRatio == 9)
        #expect(phone.engine.status.pendingSettings.isEmpty && phone.engine.status.conflicts.isEmpty)
    }

    @Test func aLostAnswerIsNotTakenForAnotherDevicesChange() async throws {
        let (phone, mac) = try await pair()
        setTherapy(phone, ratio: 8)
        server.lostResponses = 1
        await #expect(throws: (any Error).self) { try await phone.sync() }
        phone.relaunch()
        clock.advance(60)
        setTherapy(phone, ratio: 9)
        try await phone.sync()
        try await mac.sync()
        #expect(phone.engine.status.conflicts.isEmpty)
        #expect(mac.settings.load().therapy.carbRatio == 9)
    }

    // MARK: Merged sections

    @Test func alertSwitchesChangedApartAreBothKept() async throws {
        let (phone, mac) = try await pair()
        change(phone) { $0.alerts.isEnabled = true; $0.alerts.enabledLevels = [.urgentLow, .low, .high] }
        try await phone.sync()
        try await mac.sync()
        clock.advance(60)
        change(phone) { $0.alerts.predictsHigh = true }
        try await phone.sync()
        let snooze = clock.now.addingTimeInterval(1800)
        change(mac) { $0.alerts.snoozedUntil = snooze }
        try await mac.sync()
        try await phone.sync()
        for device in [phone, mac] {
            #expect(device.settings.load().alerts.predictsHigh)
            #expect(device.settings.load().alerts.snoozedUntil == snooze)
            #expect(device.engine.status.conflicts.isEmpty)
        }
    }

    @Test func excludedDaysChangedApartAreBothKept() async throws {
        let (phone, mac) = try await pair()
        change(phone) { $0.therapyLearning.setExcluded("2026-10-01", reason: .sick) }
        try await phone.sync()
        try await mac.sync()
        change(phone) { $0.therapyLearning.setExcluded("2026-10-01", reason: nil) }
        try await phone.sync()
        change(mac) { $0.therapyLearning.setExcluded("2026-10-02", reason: .exercise) }
        try await mac.sync()
        try await phone.sync()
        for device in [phone, mac] {
            let days = device.settings.load().therapyLearning.excludedDays.map(\.day)
            #expect(!days.contains("2026-10-01") && days.contains("2026-10-02"))
        }
    }

    // MARK: First Contact, wiped stores and unreadable copies

    @Test func aDeviceWithOtherTherapyAsksAtFirstContact() async throws {
        let (phone, _) = try await pair()
        let old = device()
        setTherapy(old, sensitivity: 3, ratio: 15)
        try await old.sync()
        #expect(old.settings.load().therapy.carbRatio == 15)
        #expect(old.engine.status.conflicts.map(\.kind) == [.therapy])
        #expect(try ratioOnServer() == 10)
        // Never touched here, so the server's comes without a question.
        #expect(old.settings.load().dosing.maxSingleDose == 6)
        old.engine.resolveConflict(.therapy, keeping: .server)
        try await old.sync()
        try await phone.sync()
        #expect(old.settings.load().therapy == first && phone.settings.load().therapy == first)
        #expect(phone.settings.load().therapyLearning.versions.contains { $0.therapy.carbRatio == 15 })
    }

    @Test func anEmptyServerGetsWhatADeviceHasAndNoDefaults() async throws {
        let fresh = device()
        try await fresh.sync()
        #expect(server.recordCount == 0)
        setTherapy(fresh, ratio: 8)
        try await fresh.sync()
        #expect(try ratioOnServer() == 8)
        #expect(server.record(kind: "dosing", id: "default") == nil)
    }

    @Test(arguments: ["therapy", "dosing", "alerts", "thresholds", "therapyLearning"])
    func aServerCopyThatCannotBeReadChangesNothing(_ kind: String) async throws {
        let (phone, _) = try await pair()
        change(phone) { $0.alerts.isEnabled = true; $0.thresholds = Thresholds(urgentLow: 3.1, low: 4.1, high: 9, urgentHigh: 13) }
        try await phone.sync()
        let before = phone.settings.load()
        clock.advance(60)
        for payload in [JSONValue.object([:]), .object(["targetGlucose": .number(99), "penStep": .number(1), "maxSingleDose": .number(6)]), .null] {
            clock.advance(1)
            server.serverWrite(kind: kind, id: "default", at: clock.now, payload: payload)
            try await phone.sync()
            #expect(phone.settings.load() == before)
        }
        // An edit then asks, rather than being sent for ever or overwriting what this version cannot read.
        guard kind == "therapy" else { return }
        clock.advance(60)
        setTherapy(phone, ratio: 9)
        try await phone.sync()
        let conflict = try #require(phone.engine.status.conflicts.first)
        #expect(conflict.differences(from: phone.settings.load()) == nil)
        phone.engine.resolveConflict(.therapy, keeping: .server)
        #expect(phone.settings.load().therapy.carbRatio == 9)
        phone.engine.resolveConflict(.therapy, keeping: .thisDevice)
        try await phone.sync()
        #expect(try ratioOnServer() == 9)
    }

    @Test func aWipedDeviceTakesTheServersCopyWithoutAsking() async throws {
        let (phone, _) = try await pair()
        phone.settings = InMemorySettingsStore()
        phone.relaunch()
        try await phone.sync()
        #expect(phone.settings.load().therapy == first)
        #expect(phone.settings.load().dosing.maxSingleDose == 6)
        #expect(phone.engine.status.conflicts.isEmpty)
    }

    /// The server's database was put back to an older backup.
    @Test func anOlderServerCopyAsksInsteadOfLooping() async throws {
        let (phone, _) = try await pair()
        let old = try #require(server.record(kind: "therapy", id: "default"))
        setTherapy(phone, ratio: 8)
        try await phone.sync()
        server.serverWrite(kind: "therapy", id: "default", at: old.updatedAt.date, payload: old.payload!)
        clock.advance(60)
        setTherapy(phone, ratio: 9)
        let before = server.requests.count
        try await phone.sync()
        #expect(server.requests.count - before < 8)
        #expect(phone.engine.status.conflicts.count == 1)
    }

    // MARK: Older versions

    @Test func anOlderServerStillTakesSettingsAndNeverDropsAnEditSilently() async throws {
        server.checksBase = false
        let (phone, mac) = try await pair()
        setTherapy(mac, ratio: 12)
        clock.advance(60)
        setTherapy(phone, ratio: 8)
        try await phone.sync()
        try await mac.sync()
        #expect(mac.settings.load().therapy.carbRatio == 12)
        #expect(mac.engine.status.conflicts.count == 1)
        #expect(try ratioOnServer() == 8)
    }

    @Test func aChangeFromAnOlderAppIsTakenAndLosesNoLogEntries() async throws {
        let (phone, _) = try await pair()
        setTherapy(phone, ratio: 8)
        try await phone.sync()
        clock.advance(60)
        // It never saw the change to 8, and sends its own Change Log whole.
        var older = Settings.default
        older.therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 11)
        older.therapyLearning.changes = [TherapyChange(date: clock.now, quantity: .carbRatio, old: 10, new: 11, evidence: "Entered by hand")]
        server.serverWrite(kind: "therapy", id: "default", at: clock.now, payload: try JSONValue(encoding: older.therapy))
        server.serverWrite(kind: "therapyLearning", id: "default", at: clock.now, payload: try JSONValue(encoding: older.therapyLearning))
        try await phone.sync()
        #expect(phone.settings.load().therapy.carbRatio == 11)
        let stored = try #require(try server.record(kind: "therapyLearning", id: "default")?.payload?.decode(TherapyLearning.self))
        #expect(Set(stored.changes.compactMap(\.new)).isSuperset(of: [8, 11]))
        #expect(!stored.versions.isEmpty)
    }

    /// Sync state written before versions were tracked: in step, and with an edit already queued.
    @Test func anUpdatedAppCarriesOnFromItsOldState() async throws {
        let (phone, mac) = try await pair()
        func forgetVersions(_ device: SimulatedDevice) throws {
            var state = try #require(device.stateStore.load())
            for kind in SyncKind.allCases where kind.isSettings {
                state.index[kind]?["default"]?.confirmed = nil
                state.index[kind]?["default"]?.confirmedPayload = nil
                state.index[kind]?["default"]?.sent = nil
            }
            device.stateStore.save(state)
            device.relaunch()
        }
        try forgetVersions(phone)
        setTherapy(phone, ratio: 8)
        try await phone.sync()
        #expect(phone.engine.status.conflicts.isEmpty)
        #expect(try ratioOnServer() == 8)

        setTherapy(mac, ratio: 12)
        try forgetVersions(mac)
        try await mac.sync()
        #expect(mac.engine.status.conflicts.map(\.kind) == [.therapy])
        #expect(try ratioOnServer() == 8)
    }

    @Test func stateFromBeforeConflictsStillLoads() throws {
        let data = try JSONEncoder().encode(SyncState(serverURL: "https://sync.example"))
        #expect(!String(decoding: data, as: UTF8.self).contains("settingsConflicts"))
        #expect(try JSONDecoder().decode(SyncState.self, from: data).sendable.isEmpty)
    }
}
