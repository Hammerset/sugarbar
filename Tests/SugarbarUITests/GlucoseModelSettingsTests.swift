import Foundation
import Testing

import SugarbarCore
@testable import SugarbarUI

@MainActor
@Suite struct GlucoseModelSettingsTests {
    private func makeModel(settingsStore: SettingsStore, gate: StoreWriteGate = StoreWriteGate()) -> GlucoseModel {
        GlucoseModel(
            platform: .init(signedOutMessage: "Signed out", pollsWhileSignedOut: false),
            settingsStore: settingsStore,
            mealStore: InMemoryMealStore(),
            historyStore: InMemoryHistoryStore(),
            storageGate: gate,
            alerter: nil,
            credentialStore: InMemoryCredentialStore(),
            glookoCredentialStore: InMemoryCredentialStore(),
            graphSnapshotStore: InMemoryGraphSnapshotStore(),
            forecastLog: InMemoryForecastLogStore(),
            syncSettings: SyncSettingsStore(
                defaults: UserDefaults(suiteName: "sugarbar.test.\(UUID().uuidString)")!,
                tokenStore: InMemoryCredentialStore()
            ),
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
