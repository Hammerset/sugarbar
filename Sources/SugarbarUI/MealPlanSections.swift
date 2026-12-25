import SwiftUI
import SugarbarCore

/// The Suggested Dose and the dose the user settles on, shared by the Mac window and the iOS sheet.
public struct MealPlanSections: View {
    @Binding var draft: MealDraft
    let suggestion: DoseSuggestion
    let pendingTherapySuggestions: [TherapySuggestion]
    let doseCoverage: DoseCoverage?
    let foodNotes: [FoodDoseNote]
    let settingsConflicts: [SettingsConflict]
    let penStep: Double
    let onLogDose: () -> Void
    let onSavePlan: () -> Void
    let onOpenTherapySettings: () -> Void
    let onLogEarlierDose: () -> Void

    public init(
        draft: Binding<MealDraft>,
        suggestion: DoseSuggestion,
        pendingTherapySuggestions: [TherapySuggestion] = [],
        doseCoverage: DoseCoverage? = nil,
        foodNotes: [FoodDoseNote] = [],
        settingsConflicts: [SettingsConflict] = [],
        penStep: Double,
        onLogDose: @escaping () -> Void,
        onSavePlan: @escaping () -> Void,
        onOpenTherapySettings: @escaping () -> Void,
        onLogEarlierDose: @escaping () -> Void
    ) {
        _draft = draft
        self.suggestion = suggestion
        self.pendingTherapySuggestions = pendingTherapySuggestions
        self.doseCoverage = doseCoverage
        self.foodNotes = foodNotes
        self.settingsConflicts = settingsConflicts
        self.penStep = penStep
        self.onLogDose = onLogDose
        self.onSavePlan = onSavePlan
        self.onOpenTherapySettings = onOpenTherapySettings
        self.onLogEarlierDose = onLogEarlierDose
    }

    public var body: some View {
        Section {
            SuggestedDoseRows(suggestion: suggestion, doseCoverage: doseCoverage, onLogEarlierDose: onLogEarlierDose)
            ForEach(settingsConflicts.filter { [.therapy, .dosing].contains($0.kind) }) { conflict in
                Label("\(conflict.name) differ from the server's. This dose uses this device's.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            FoodDoseNotes(notes: foodNotes)
            ForEach(pendingTherapySuggestions, id: \.quantity) { pending in
                Label {
                    Text("Not used yet: " + pending.text)
                } icon: {
                    Image(systemName: "lightbulb").foregroundStyle(.orange)
                }
                .font(.footnote)
            }
            if !pendingTherapySuggestions.isEmpty || suggestion.withheldReasons.contains(.noTherapySettings) {
                Button("Open Therapy Settings", action: onOpenTherapySettings)
            }
        } header: {
            Text("Suggested Dose")
        }
        .onAppear { draft.adoptSuggestion(suggestion.dose?.units) }
        .onChange(of: suggestion) { _, new in draft.adoptSuggestion(new.dose?.units) }

        Section {
            unitsRow("Dose", value: Binding(get: { draft.plannedUnits }, set: { draft.setPlannedUnits($0) }))
            Toggle("Split the dose", isOn: $draft.splitsDose)
                .disabled(draft.takenUnits > 0)
            if draft.splitsDose && draft.takenUnits == 0 {
                unitsRow("Now", value: $draft.nowUnits)
                LabeledContent("Later", value: "\(formatUnits(max(0, draft.plannedUnits - draft.nowUnits))) u")
            }
            if draft.takenUnits > 0 {
                LabeledContent("Logged so far", value: "\(formatUnits(draft.takenUnits)) u")
            }
            HStack {
                Button(draft.unitsToLogNow > 0 ? "Log \(formatUnits(draft.unitsToLogNow)) u Now…" : "Log Dose…", action: onLogDose)
                    .disabled(draft.unitsToLogNow <= 0)
                Spacer()
                Button(draft.isEditingPlan ? "Save Plan" : "Save as Plan", action: onSavePlan)
                    .disabled(!draft.isValid)
            }
        } header: {
            Text("Your Dose")
        } footer: {
            if draft.splitsDose && draft.takenUnits == 0 {
                Text("Log the first part now; the rest shows as a reminder on the plan.")
            }
        }
    }

    private func unitsRow(_ label: String, value: Binding<Double>) -> some View {
        LabeledContent(label) {
            HStack {
                TextField("0", value: value, format: .number.precision(.fractionLength(0...1)))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 60)
                    .decimalKeyboard()
                Text("u").foregroundStyle(.secondary)
                Stepper(label, value: value, in: 0...maxManualDoseUnits, step: penStep)
                    .labelsHidden()
            }
        }
    }

}

/// The parts of the app's calculation, or why there is none.
public struct SuggestedDoseRows: View {
    let suggestion: DoseSuggestion
    let doseCoverage: DoseCoverage?
    let onLogEarlierDose: () -> Void

    public init(suggestion: DoseSuggestion, doseCoverage: DoseCoverage? = nil, onLogEarlierDose: @escaping () -> Void = {}) {
        self.suggestion = suggestion
        self.doseCoverage = doseCoverage
        self.onLogEarlierDose = onLogEarlierDose
    }

    public var body: some View {
        switch suggestion {
        case let .suggested(dose):
            LabeledContent("Suggested") {
                Text("\(formatUnits(dose.units)) u")
                    .font(.title3.weight(.semibold))
            }
            part("Meal", "\(formatGrams(dose.carbsGrams)) g ÷ \(number(dose.carbRatio)) g/u", dose.mealUnits)
            part("Correction", "(\(formatMmolPerL(dose.currentGlucose)) − \(formatMmolPerL(dose.targetGlucose))) ÷ \(number(dose.insulinSensitivity))", dose.correctionUnits)
            part("Insulin on board", "of \(String(format: "%.1f", dose.insulinOnBoard)) u", -dose.insulinOnBoardDeduction)
            missingDosesNote
            Text(roundingLine(dose))
                .font(.footnote)
                .foregroundStyle(dose.wasCapped ? .orange : .secondary)
        case let .withheld(reasons):
            ForEach(reasons, id: \.message) { reason in
                Text(reason.message)
                    .foregroundStyle(reason == .glucoseLow ? .orange : .secondary)
            }
        }
    }

    private var missingDosesNote: some View {
        let prominent = doseCoverage?.mayBeMissingDoses == true
        return VStack(alignment: .leading, spacing: 4) {
            if prominent {
                Text(DoseCoverage.note)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            if prominent, let newest = doseCoverage?.newestPenDose {
                Text("Newest pen Dose: \(newest.formatted(.relative(presentation: .named))).")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if prominent, let scan = doseCoverage?.lastScan {
                Text("Pen last read in full: \(scan.formatted(.relative(presentation: .named))).")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Button("Log an Earlier Dose…", action: onLogEarlierDose)
        }
    }

    private func part(_ label: String, _ detail: String, _ units: Double) -> some View {
        LabeledContent {
            Text(String(format: "%+.1f u", units)).monospacedDigit()
        } label: {
            Text(label)
            Text(detail)
        }
    }

    private func roundingLine(_ dose: SuggestedDose) -> String {
        var line = "\(String(format: "%.1f", dose.unroundedUnits)) u rounded down to the \(formatUnits(dose.penStep)) u pen step."
        if dose.wasCapped { line += " Capped at your maximum of \(formatUnits(dose.maxSingleDose)) u." }
        return line
    }

    private func number(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }
}
