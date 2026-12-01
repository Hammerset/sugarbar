import SwiftUI
import SugarbarCore
import SugarbarUI

struct DosingSettingsView: View {
    let model: GlucoseViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var dosing: DosingSettings

    init(model: GlucoseViewModel) {
        self.model = model
        _dosing = State(initialValue: model.settings.dosing)
    }

    var body: some View {
        Form {
            Section {
                DosingSettingsFields(dosing: $dosing)
            } footer: {
                Text(DosingSettingsFields.note)
            }
        }
        .navigationTitle("Dose Settings")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let dosing = dosing
                    model.updateSettings { $0.dosing = dosing }
                    dismiss()
                }
            }
        }
    }
}
