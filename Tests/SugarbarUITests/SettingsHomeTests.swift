import Foundation
import Testing

import SugarbarCore
@testable import SugarbarUI

@Suite struct SettingsHomeTests {
    @Test func saysWhereSettingsAreKept() {
        #expect(settingsHomeText(SyncStatus(lastSync: Date()), isEnabled: false).contains("on this device only"))
        #expect(settingsHomeText(SyncStatus(), isEnabled: true).contains("not reached your server yet"))
        #expect(settingsHomeText(SyncStatus(lastSync: Date()), isEnabled: true).hasPrefix("Kept on your server"))
        let waiting = settingsHomeText(SyncStatus(lastSync: Date(), pendingCount: 1, pendingSettings: [.therapy]), isEnabled: true)
        #expect(waiting.contains("not on your server yet: Therapy Settings"))
    }
}
