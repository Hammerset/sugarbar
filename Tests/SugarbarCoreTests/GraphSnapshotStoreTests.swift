import Foundation
import Testing

@testable import SugarbarCore

private let sampleSnapshot = GraphSnapshot(
    latest: Reading(value: 5.5, timestamp: Date(timeIntervalSince1970: 1_719_400_500), trend: .rising),
    history: [
        Reading(value: 5.0, timestamp: Date(timeIntervalSince1970: 1_719_400_000), trend: .notDetermined),
    ],
    sensorActivation: Date(timeIntervalSince1970: 1_719_000_000)
)

@Suite struct UserDefaultsGraphSnapshotStoreTests {
    private let scratch = TestDefaults()

    private func freshStore() -> UserDefaultsGraphSnapshotStore {
        UserDefaultsGraphSnapshotStore(defaults: scratch.defaults)
    }

    @Test func returnsNilWhenEmpty() {
        #expect(freshStore().load() == nil)
    }

    @Test func roundTripsSnapshot() {
        let store = freshStore()
        store.save(sampleSnapshot)
        #expect(store.load() == sampleSnapshot)
    }

    @Test func overwritesPreviousSnapshot() {
        let store = freshStore()
        store.save(sampleSnapshot)
        let updated = GraphSnapshot(latest: nil, history: [], sensorActivation: nil)
        store.save(updated)
        #expect(store.load() == updated)
    }
}
