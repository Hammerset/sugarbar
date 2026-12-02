import Foundation
import Observation
import SugarbarCore
import SugarbarUI
import UIKit
import WidgetKit

/// The shared model plus what only the phone has: Apple Health mirroring and widget reloads.
@MainActor
@Observable
final class GlucoseViewModel: GlucoseModel {
    /// The scene and background refreshes use this one instance, so neither works from its own caches.
    static let shared = GlucoseViewModel()

    private(set) var healthKitError: String?
    private(set) var healthAccess: HealthAccess

    private let mealStore: MealStore
    private let mealWriter: HealthKitMealWriter
    private let reloadWidgets: () -> Void
    private let mealMirrorQueue: MealMirrorQueue
    private var isMirroringMeals = false

    init(
        mealStore: MealStore = IOSStorage.gated.meals,
        mealWriter: HealthKitMealWriter = HealthKitMealWriter(),
        reloadWidgets: @escaping () -> Void = { WidgetCenter.shared.reloadAllTimelines() },
        mealMirrorQueue: MealMirrorQueue = MealMirrorQueue()
    ) {
        self.mealStore = mealStore
        self.mealWriter = mealWriter
        self.healthAccess = mealWriter.access
        self.reloadWidgets = reloadWidgets
        self.mealMirrorQueue = mealMirrorQueue
        let alerter = GlucoseAlerter(allowsTimeSensitive: true)
        super.init(
            platform: .init(signedOutMessage: "Sign in to see your glucose", pollsWhileSignedOut: false),
            settingsStore: IOSStorage.gated.settings,
            mealStore: mealStore,
            historyStore: IOSStorage.history,
            storageGate: IOSStorage.gated.gate,
            alerter: alerter
        )
        alerter.defersToServer = { [weak self] in
            serverOwnsAlerts(
                self?.sync.serverAlerts,
                deviceReference: PushRegistration.reference,
                isInForeground: UIApplication.shared.applicationState == .active,
                now: Date()
            )
        }
    }

    override func start() {
        super.start()
        healthAccess = mealWriter.access
        if !mealMirrorQueue.pending.isEmpty { Task { await mirrorMeals() } }
        Task { await PushRegistration.registerIfNeeded() }
    }


    /// Only eaten Meals reach Apple Health; a plan turned into the eaten Meal is written then.
    override func saveMeal(_ meal: Meal) {
        let wasEaten = meals.contains { $0.id == meal.id && $0.isEaten }
        if meal.isEaten || wasEaten { mealMirrorQueue.add([meal.id]) }
        super.saveMeal(meal)
        Task { await mirrorMeals() }
    }

    override func deleteMeal(_ meal: Meal) {
        if meal.isEaten { mealMirrorQueue.add([meal.id]) }
        super.deleteMeal(meal)
        Task { await mirrorMeals() }
    }

    override func syncedMealsWillChange(_ ids: [UUID]) {
        mealMirrorQueue.add(ids)
    }

    override func syncedChangesApplied(_ changes: SyncAppliedChanges) {
        reloadWidgets()
        if !changes.meals.isEmpty { Task { await mirrorMeals() } }
    }

    override func glucoseSnapshotChanged() {
        reloadWidgets()
    }

    @discardableResult
    func authorizeHealth() async -> HealthAccess {
        healthAccess = await mealWriter.authorize()
        if healthAccess != .allowed { healthKitError = nil }
        return healthAccess
    }

    /// Delete-then-write by Meal id, one Meal at a time, so a Meal that is saved twice, arrives twice or
    /// was interrupted by an app kill is in Health once. A Meal stays queued until Health matches the store.
    private func mirrorMeals() async {
        guard !isMirroringMeals, !mealMirrorQueue.pending.isEmpty else { return }
        isMirroringMeals = true
        defer { isMirroringMeals = false }
        // Undetermined or denied keeps the queue, so the Meals reach Health once access is granted.
        guard await authorizeHealth() == .allowed else { return }
        while let id = mealMirrorQueue.pending.first {
            let meal = mealStore.load().first { $0.id == id }
            do {
                try await mealWriter.delete(mealId: id)
                if let meal, meal.isEaten { try await mealWriter.write(meal) }
            } catch {
                logDiagnostic("healthkit", error)
                healthKitError = "Saved here, but not yet in Apple Health: \(error.sugarbarMessage)"
                return
            }
            // Edited while Health was being written: it goes round again with the new version.
            if mealStore.load().first(where: { $0.id == id }) == meal { mealMirrorQueue.remove(id) }
        }
        healthKitError = nil
    }
}
