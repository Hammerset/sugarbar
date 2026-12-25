import SwiftUI
import SugarbarCore
import SugarbarUI

struct TherapySettingsSection: View {
    let model: GlucoseModel

    @State private var therapy: TherapySettings
    @State private var error: String?
    @State private var didSave = false

    init(model: GlucoseModel) {
        self.model = model
        _therapy = State(initialValue: model.settings.therapy)
    }

    var body: some View {
        SettingsConflictSections(model: model, kinds: [.therapy, .dosing])
        if let proposal = model.therapyProposal {
            Section {
                TherapyProposalRows(proposal: proposal, onApprove: model.approveTherapyProposal, onReject: model.rejectTherapyProposal)
            } header: {
                Text("Proposed Therapy Settings")
            } footer: {
                Text(TherapyProposalRows.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            ForEach(model.therapySuggestions, id: \.quantity) { suggestion in
                TherapySuggestionRow(
                    suggestion: suggestion,
                    onAccept: { model.acceptSuggestion(suggestion) },
                    onDismiss: { model.dismissSuggestion(suggestion) }
                )
            }
            TherapySettingsFields(therapy: $therapy)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Save Therapy Settings") { save() }
                if didSave {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        } header: {
            Text("Therapy Settings (Forecast)")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(TherapySettingsFields.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SettingsHomeLine(coordinator: model.sync)
            }
        }
        .onChange(of: therapy) { didSave = false }
        .onChange(of: model.settings.therapy) { _, saved in therapy = saved }

        Section {
            TherapyEstimateRows(
                estimate: model.therapyEstimate,
                therapy: model.settings.therapy,
                isEstimating: model.isEstimatingTherapy,
                onEstimate: model.recomputeTherapyEstimate
            )
        } header: {
            Text("Learned from History")
        } footer: {
            Text(TherapyEstimateRows.note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task { model.refreshTherapyEstimateIfDue() }

        Section {
            CalibrationProposalRows(
                report: model.calibration,
                proposal: model.calibrationProposal,
                isCalibrating: model.isCalibrating,
                onCalibrate: model.recalibrate,
                onApprove: model.approveCalibration,
                onReject: model.rejectCalibration
            )
        } header: {
            Text("Forecast Calibration")
        } footer: {
            Text(CalibrationProposalRows.note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task { model.refreshCalibrationIfDue() }

        Section {
            ExcludedDaysRows(days: model.settings.therapyLearning.excludedDays, onSet: model.setExcludedDay)
        } header: {
            Text("Days Left Out of Calibration")
        } footer: {
            Text(ExcludedDaysRows.note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section(ForecastAccuracyRows.header) {
            ForecastAccuracyRows(review: model.forecastReview)
        }

        Section {
            ForecastLearningRows(learning: model.forecastReview?.learning)
        } header: {
            Text("Forecast Timing Learned from History")
        } footer: {
            Text(ForecastLearningRows.note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section {
            TherapyVersionRows(
                versions: model.settings.therapyLearning.versions,
                current: model.settings.therapy,
                scores: model.versionScores,
                onRollBack: model.rollBack
            )
        } header: {
            Text("Therapy Settings Versions")
        } footer: {
            Text(TherapyVersionRows.note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Therapy Changes") {
            TherapyChangeLogRows(changes: model.settings.therapyLearning.changes)
        }
    }

    private func save() {
        if let message = therapy.validationError {
            error = message
            didSave = false
            return
        }
        error = nil
        model.saveTherapy(therapy)
        didSave = true
    }
}
