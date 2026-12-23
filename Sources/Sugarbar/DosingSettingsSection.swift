import SwiftUI
import SugarbarCore
import SugarbarUI

struct DosingSettingsSection: View {
    let model: GlucoseModel
    @State private var dosing: DosingSettings

    init(model: GlucoseModel) {
        self.model = model
        _dosing = State(initialValue: model.settings.dosing)
    }

    var body: some View {
        Section {
            DosingSettingsFields(dosing: $dosing)
        } header: {
            Text("Dose Suggestion (Plan Meal)")
        } footer: {
            Text(DosingSettingsFields.note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onChange(of: model.settings.dosing) { _, saved in dosing = saved }
        .onChange(of: dosing) { _, newValue in
            model.updateSettings { $0.dosing = newValue }
        }
    }
}
