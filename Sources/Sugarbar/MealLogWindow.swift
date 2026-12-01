import AppKit
import SwiftUI
import SugarbarCore
import SugarbarUI

struct MealLogWindow: View {
    let model: BarViewModel
    var onOpenSettings: () -> Void = {}

    @State private var mode: MealEntryMode
    @State private var draft = MealDraft()
    @State private var doseDraft: DoseDraft?
    @State private var doseCountsTowardPlan = true
    @State private var pendingDelete: Meal?

    init(model: BarViewModel, mode: MealEntryMode = .log, onOpenSettings: @escaping () -> Void = {}) {
        self.model = model
        self.onOpenSettings = onOpenSettings
        _mode = State(initialValue: mode)
    }

    var body: some View {
        HStack(spacing: 0) {
            Form {
                if draft.editing?.isEaten != true {
                    Picker("Mode", selection: $mode) {
                        Text("Plan a Meal").tag(MealEntryMode.plan)
                        Text("Eating Now").tag(MealEntryMode.log)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                reviewSection
                if mode == .plan {
                    MealPlanSections(
                        draft: $draft,
                        suggestion: model.doseSuggestion(carbs: draft.carbsGrams),
                        pendingTherapySuggestions: model.therapySuggestions,
                        doseCoverage: model.doseCoverage,
                        penStep: model.settings.dosing.penStep,
                        onLogDose: openDoseEntry,
                        onSavePlan: { save(as: .planned) },
                        onOpenTherapySettings: onOpenSettings,
                        onLogEarlierDose: openEarlierDoseEntry
                    )
                    if doseDraft != nil { doseSection }
                }
            }
            .formStyle(.grouped)
            .frame(width: 440)
            Divider()
            recentList
                .frame(width: 280)
        }
        .frame(minHeight: 420, idealHeight: 720)
        .confirmationDialog(
            "Delete this meal?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { meal in
            Button("Delete", role: .destructive) { delete(meal) }
        } message: { meal in
            Text(mealSummaryLine(meal))
        }
    }

    private var reviewSection: some View {
        Section {
            MealReviewFields(draft: $draft, mode: mode)
            if mode == .log {
                HStack {
                    Spacer()
                    if draft.editing != nil {
                        Button("Cancel Edit") { reset() }
                            .keyboardShortcut(.cancelAction)
                    }
                    Button(draft.editing?.isEaten == true ? "Save Changes" : "Save Meal") { save(as: .eaten) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!draft.isValid)
                }
            }
        } header: {
            Text(title)
        } footer: {
            if model.syncSettings.configuration() == nil {
                Text("Saved on this Mac only: not written to Apple Health and not shown on the phone.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var recentList: some View {
        let recent = recentMeals(model.meals)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Plans and Recent Meals")
                .font(.headline)
                .padding([.top, .horizontal], 16)
            if recent.isEmpty {
                Text("Meal Plans and Meals from the last two weeks show here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                Spacer()
            } else {
                List(recent) { meal in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(mealSummaryLine(meal))
                                .font(.callout)
                                .foregroundStyle(meal.id == draft.editing?.id ? Color.accentColor : .primary)
                                .lineLimit(2)
                            if meal.isEaten {
                                GlookoStatusText(model.sync.glooko.status(of: meal), isSending: model.sync.glooko.isSending)
                            }
                        }
                        Spacer()
                        if meal.isPlanned {
                            Button("Eating Now", systemImage: "fork.knife") { start(MealDraft(eating: meal), mode: .log) }
                                .help("I'm eating now: log what is on the plate")
                        }
                        Button("Edit", systemImage: "pencil") { edit(meal) }
                        Button("Delete", systemImage: "trash") { pendingDelete = meal }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .contextMenu {
                        if meal.isPlanned {
                            Button("I'm Eating Now") { start(MealDraft(eating: meal), mode: .log) }
                        }
                        Button("Edit") { edit(meal) }
                        Button("Delete", role: .destructive) { pendingDelete = meal }
                    }
                }
            }
        }
    }

    private var title: String {
        if mode == .plan { return draft.isEditingPlan ? "Edit Plan" : "Plan a Meal" }
        if draft.isEditingPlan { return "Eating Now" }
        return draft.editing == nil ? "Log Meal" : "Edit Meal"
    }

    private var doseSection: some View {
        Section {
            DoseEntryFields(
                draft: Binding(get: { doseDraft ?? DoseDraft() }, set: { doseDraft = $0 }),
                defaultName: model.defaultInsulinName(for: doseDraft?.kind ?? .bolus)
            )
            let warning = doseDraft.flatMap(model.stackingWarning(for:))
            if let warning, let doseDraft {
                StackingWarningView(warning: warning, doseUnits: doseDraft.units, doseTime: doseDraft.timestamp)
            }
            HStack {
                Spacer()
                Button("Cancel") { doseDraft = nil }
                Button(StackingWarningView.saveTitle(warning, base: "Save Dose")) { saveDose() }
                    .disabled(doseDraft?.isValid != true)
            }
        } header: {
            Text(doseCountsTowardPlan ? "Log Dose" : "Log an Earlier Dose")
        }
    }

    private func edit(_ meal: Meal) {
        start(MealDraft(editing: meal), mode: meal.isPlanned ? .plan : .log)
    }

    private func start(_ newDraft: MealDraft, mode newMode: MealEntryMode) {
        draft = newDraft
        mode = newMode
        doseDraft = nil
    }

    private func openDoseEntry() {
        var dose = DoseDraft()
        dose.units = draft.unitsToLogNow
        dose.kind = .bolus
        doseDraft = dose
        doseCountsTowardPlan = true
    }

    private func openEarlierDoseEntry() {
        doseDraft = DoseDraft()
        doseCountsTowardPlan = false
    }

    /// Logging part of the plan's dose keeps the plan, so what is left stays visible as a reminder.
    private func saveDose() {
        guard let entry = doseDraft,
              let dose = entry.dose(defaultName: model.defaultInsulinName(for: entry.kind)) else { return }
        model.saveManualDose(dose, replacing: nil)
        doseDraft = nil
        guard doseCountsTowardPlan, dose.kind == .bolus else { return }
        draft.takenUnits += dose.units
        let state: MealState = draft.editing?.isEaten == true ? .eaten : .planned
        guard let meal = draft.meal(state: state) else { return }
        model.saveMeal(meal)
        draft.markSaved(meal)
    }

    private func delete(_ meal: Meal) {
        model.deleteMeal(meal)
        if meal.id == draft.editing?.id { reset() }
    }

    private func save(as state: MealState) {
        guard let meal = draft.meal(state: state) else { return }
        model.saveMeal(meal)
        reset()
    }

    private func reset() {
        start(MealDraft(), mode: mode)
    }
}
