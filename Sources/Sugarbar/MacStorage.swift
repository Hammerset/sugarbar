import AppKit
import SugarbarCore

/// The Mac's Settings and Meals stores, migrated from the App Group and gated against a wiped domain.
@MainActor
struct MacStorage {
    let settings: SettingsStore
    let meals: MealStore
    let foods: FoodStore
    let notes: ContextNoteStore
    let history: HistoryStore
    let gate: StoreWriteGate

    static func prepare(defaults: UserDefaults = .sugarbarShared) -> MacStorage {
        SharedDefaultsMigration.run(
            from: defaults.persistentDomain(forName: sugarbarAppGroupIdentifier),
            into: defaults
        )
        let history = FileHistoryStore()
        let gated = GatedStorage(defaults: defaults, historyHasData: history.earliestReadingDate() != nil)
        return MacStorage(settings: gated.settings, meals: gated.meals, foods: gated.foods, notes: gated.notes, history: history, gate: gated.gate)
    }

    /// Returns false when the user chose to quit rather than start from empty Settings and Meals.
    func confirmEmptyStorageIfNeeded() -> Bool {
        guard !gate.isOpen else { return true }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = GatedStorage.emptyStorageTitle
        alert.informativeText = GatedStorage.emptyStorageMessage
            + " Quit to restore a backup first, or start with default Settings and no Meals."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Start with Defaults")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        gate.unlock()
        return true
    }
}
