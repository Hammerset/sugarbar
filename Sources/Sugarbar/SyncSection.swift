import SwiftUI
import SugarbarUI

struct SyncSection: View {
    let model: GlucoseModel

    var body: some View {
        SettingsConflictSections(model: model)
        Section {
            SyncSettingsRows(coordinator: model.sync, store: model.syncSettings)
        } header: {
            Text("Sync")
        } footer: {
            Text(SyncSettingsRows.footer)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
