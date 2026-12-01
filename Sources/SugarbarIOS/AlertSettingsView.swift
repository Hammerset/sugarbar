import SwiftUI
import SugarbarCore
import SugarbarUI

struct AlertSettingsView: View {
    let model: GlucoseViewModel
    @State private var alerts: AlertSettings

    init(model: GlucoseViewModel) {
        self.model = model
        _alerts = State(initialValue: model.settings.alerts)
    }

    var body: some View {
        Form {
            Section {
                AlertSettingsRows(settings: $alerts)
            } footer: {
                Text(AlertSettingsRows.footer)
            }
        }
        .navigationTitle("Alerts")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: alerts) { _, newValue in
            model.updateSettings { $0.alerts = newValue }
        }
    }
}
