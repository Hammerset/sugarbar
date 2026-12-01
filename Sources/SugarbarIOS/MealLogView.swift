import SwiftUI
import SugarbarCore
import SugarbarUI

struct MealLogView: View {
    let model: GlucoseViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var mode: MealEntryMode
    @State private var draft = MealDraft()
    @State private var doseDraft = DoseDraft()
    @State private var showDoseLog = false
    @State private var showTherapySettings = false
    @State private var showEarlierDoseLog = false

    init(model: GlucoseViewModel, mode: MealEntryMode = .log) {
        self.model = model
        _mode = State(initialValue: mode)
    }

    var body: some View {
        NavigationStack {
            Form {
                if draft.editing?.isEaten != true {
                    Section {
                        Picker("Mode", selection: $mode) {
                            Text("Plan").tag(MealEntryMode.plan)
                            Text("Eating now").tag(MealEntryMode.log)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                reviewSection
                if mode == .plan {
                    MealPlanSections(
                        draft: $draft,
                        suggestion: model.doseSuggestion(carbs: draft.carbsGrams),
                        pendingTherapySuggestions: model.therapySuggestions,
                        doseCoverage: model.doseCoverage,
                        penStep: model.settings.dosing.penStep,
                        onLogDose: openDoseLog,
                        onSavePlan: { save(as: .planned) },
                        onOpenTherapySettings: { showTherapySettings = true },
                        onLogEarlierDose: { showEarlierDoseLog = true }
                    )
                }
                recentSection
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .plan ? "Save Plan" : "Save") { save(as: mode == .plan ? .planned : .eaten) }
                        .disabled(!draft.isValid)
                }
            }
            .sheet(isPresented: $showTherapySettings, onDismiss: model.reloadSettings) {
                NavigationStack { TherapySettingsView(model: model) }
            }
            .sheet(isPresented: $showEarlierDoseLog) {
                DoseLogView(model: model)
            }
            .sheet(isPresented: $showDoseLog) {
                DoseLogView(model: model, initialDraft: doseDraft) { dose in
                    Task { await doseLogged(dose) }
                }
            }
        }
    }

    private var title: String {
        if mode == .plan { return draft.isEditingPlan ? "Edit Plan" : "Plan Meal" }
        if draft.isEditingPlan { return "Eating Now" }
        return draft.editing == nil ? "Log Meal" : "Edit Meal"
    }

    private var reviewSection: some View {
        Section {
            MealReviewFields(draft: $draft, mode: mode)
        }
    }

    @ViewBuilder
    private var recentSection: some View {
        let recent = recentMeals(model.meals)
        if !recent.isEmpty {
            Section {
                ForEach(recent) { meal in
                    HStack {
                        Button {
                            start(MealDraft(editing: meal), mode: meal.isPlanned ? .plan : .log)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mealSummaryLine(meal))
                                    .foregroundStyle(meal.id == draft.editing?.id ? Color.accentColor : .primary)
                                if meal.isEaten {
                                    GlookoStatusText(model.sync.glooko.status(of: meal), isSending: model.sync.glooko.isSending)
                                }
                            }
                        }
                        if meal.isPlanned {
                            Spacer()
                            Button("Eating Now") { start(MealDraft(eating: meal), mode: .log) }
                                .buttonStyle(.bordered)
                        }
                    }
                    .buttonStyle(.borderless)
                }
                .onDelete { offsets in
                    for meal in offsets.map({ recent[$0] }) {
                        Task { await model.deleteMeal(meal) }
                        if meal.id == draft.editing?.id { start(MealDraft(), mode: mode) }
                    }
                }
            } header: {
                Text("Plans and Recent Meals")
            } footer: {
                Text("Tap to edit, swipe to delete.")
            }
        }
    }

    private func start(_ newDraft: MealDraft, mode newMode: MealEntryMode) {
        draft = newDraft
        mode = newMode
    }

    private func openDoseLog() {
        var dose = DoseDraft()
        dose.units = draft.unitsToLogNow
        dose.kind = .bolus
        doseDraft = dose
        showDoseLog = true
    }

    /// Logging part of the plan's dose keeps the plan, so what is left stays visible as a reminder.
    private func doseLogged(_ dose: InsulinDose) async {
        guard dose.kind == .bolus else { return }
        draft.takenUnits += dose.units
        let state: MealState = draft.editing?.isEaten == true ? .eaten : .planned
        guard let meal = draft.meal(state: state) else { return }
        await model.saveMeal(meal)
        draft.markSaved(meal)
    }

    private func save(as state: MealState) {
        guard let meal = draft.meal(state: state) else { return }
        Task { await model.saveMeal(meal) }
        dismiss()
    }
}
