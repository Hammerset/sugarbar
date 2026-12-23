import Foundation
import Testing

import SugarbarCore
@testable import SugarbarUI

private struct NoCredentials: CredentialStore {
    func loadCredentials() -> Credentials? { nil }
    func saveCredentials(_ credentials: Credentials) {}
    func clearCredentials() {}
    func loadToken() -> String? { nil }
    func saveToken(_ token: String) {}
    func clearToken() {}
}

@MainActor
@Suite final class GlucoseModelSettingsTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "sugarbar.test.\(UUID().uuidString)")

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeModel(settingsStore: SettingsStore, gate: StoreWriteGate = StoreWriteGate()) -> GlucoseModel {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: directory.appending(path: "defaults").path)!
        return GlucoseModel(
            platform: .init(signedOutMessage: "Signed out", pollsWhileSignedOut: false),
            settingsStore: settingsStore,
            mealStore: InMemoryMealStore(),
            foodStore: FoodStore(),
            noteStore: ContextNoteStore(),
            historyStore: InMemoryHistoryStore(),
            storageGate: gate,
            alerter: nil,
            credentialStore: NoCredentials(),
            graphSnapshotStore: UserDefaultsGraphSnapshotStore(defaults: defaults),
            forecastLog: FileForecastLogStore(directory: directory.appending(path: "forecasts")),
            syncSettings: SyncSettingsStore(defaults: defaults, tokenStore: NoCredentials()),
            syncStateStore: InMemorySyncStateStore()
        )
    }

    @Test func savingOneSectionKeepsASectionThatChangedInTheStoreSince() {
        let store = InMemorySettingsStore()
        let model = makeModel(settingsStore: store)

        var synced = store.load()
        synced.therapy.insulinSensitivity = 2.5
        store.save(synced)

        var alerts = AlertSettings.default
        alerts.isEnabled.toggle()
        model.updateSettings { $0.alerts = alerts }

        #expect(store.load().therapy.insulinSensitivity == 2.5)
        #expect(store.load().alerts == alerts)
        #expect(model.settings == store.load())
    }

    @Test func changesAddUpInMemoryWhileNothingCanBeStored() {
        let base = InMemorySettingsStore()
        let gate = StoreWriteGate(open: false)
        let model = makeModel(settingsStore: GatedSettingsStore(base, gate: gate), gate: gate)

        model.acknowledgeDisclaimer()
        model.updateSettings { $0.pollCadence = 120 }

        #expect(model.settings.disclaimerAcknowledged)
        #expect(model.settings.pollCadence == 120)
        #expect(base.load() == .default)
    }
}
