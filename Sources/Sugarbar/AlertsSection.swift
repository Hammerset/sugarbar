import SwiftUI
import SugarbarCore
import SugarbarUI

struct AlertsSection: View {
    let model: GlucoseModel
    @State private var alerts: AlertSettings

    init(model: GlucoseModel) {
        self.model = model
        _alerts = State(initialValue: model.settings.alerts)
    }

    var body: some View {
        Section {
            AlertSettingsRows(settings: $alerts, lowThreshold: model.settings.thresholds.low)
        } header: {
            Text("Alerts")
        } footer: {
            Text(AlertSettingsRows.footer)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onChange(of: model.settings.alerts) { _, saved in alerts = saved }
        .onChange(of: alerts) { _, newValue in
            model.updateSettings { $0.alerts = newValue }
        }
    }
}
