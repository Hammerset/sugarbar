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

    let penScanner: PenScanner
    /// Kept on this phone, which is what scans.
    var defaultPenInsulin: PenInsulin? {
        didSet { PenInsulin.save(defaultPenInsulin, to: penDefaults) }
    }

    @ObservationIgnored private let penDefaults: UserDefaults

    private let mealStore: MealStore
    private let mealWriter: HealthKitMealWriter
    private let reloadWidgets: () -> Void
    private let mealMirrorQueue: MealMirrorQueue
    private let lockScreenStore = LockScreenStateStore()
    private var isMirroringMeals = false

    init(
        mealStore: MealStore = IOSStorage.gated.meals,
        historyStore: HistoryStore = IOSStorage.history,
        penScanner: PenScanner? = nil,
        penDefaults: UserDefaults = .standard,
        mealWriter: HealthKitMealWriter = HealthKitMealWriter(),
        reloadWidgets: @escaping () -> Void = { WidgetCenter.shared.reloadAllTimelines() },
        mealMirrorQueue: MealMirrorQueue = MealMirrorQueue()
    ) {
        self.mealStore = mealStore
        self.penScanner = penScanner ?? NFCPenScanner()
        self.penDefaults = penDefaults
        self.defaultPenInsulin = PenInsulin.load(from: penDefaults)
        self.mealWriter = mealWriter
        self.healthAccess = mealWriter.access
        self.reloadWidgets = reloadWidgets
        self.mealMirrorQueue = mealMirrorQueue
        let alerter = GlucoseAlerter(allowsTimeSensitive: true)
        super.init(
            platform: .init(signedOutMessage: "Sign in to see your glucose", pollsWhileSignedOut: false),
            settingsStore: IOSStorage.gated.settings,
            mealStore: mealStore,
            foodStore: IOSStorage.gated.foods,
            noteStore: IOSStorage.gated.notes,
            historyStore: historyStore,
            storageGate: IOSStorage.gated.gate,
            alerter: alerter
        )
        alerter.defersToServer = { [weak self] in
            serverOwnsAlerts(self?.serverAlerts, deviceReference: PushRegistration.reference, now: Date())
        }
    }

    /// Fetched directly before alerting: a background poll never syncs, and right after opening the synced copy is stale.
    private var fetchedServerAlerts: ServerAlertStatus?
    private var lastStatusFetch: Date?

    var serverAlerts: ServerAlertStatus? { newestServerAlertStatus(sync.serverAlerts, fetchedServerAlerts) }

    override func prepareAlerts() async {
        guard PushRegistration.reference != nil, let configuration = SyncSettingsStore().configuration() else { return }
        let now = Date()
        if let checked = serverAlerts?.checkedDate, now.timeIntervalSince(checked) < 5 * 60 { return }
        // The server refreshes an unchanged status only every 10 minutes, so asking every poll would mostly get the same one.
        if let lastStatusFetch, now.timeIntervalSince(lastStatusFetch) < 5 * 60 { return }
        lastStatusFetch = now
        let client = SyncClient(configuration: configuration, transport: URLSessionTransport())
        let fetch = Task { try await client.serverAlertStatus() }
        let timeout = Task { try await Task.sleep(for: .seconds(8)); fetch.cancel() }
        defer { timeout.cancel() }
        do {
            fetchedServerAlerts = newestServerAlertStatus(fetchedServerAlerts, try await fetch.value)
        } catch {
            logDiagnostic("serverAlertStatus", error)
        }
    }

    override func start() {
        super.start()
        healthAccess = mealWriter.access
        if !mealMirrorQueue.pending.isEmpty { Task { await mirrorMeals() } }
        Task { await PushRegistration.registerIfNeeded() }
        publishLockScreen(opened: true)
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
        if !isSignedIn { publishLockScreen() }
        reloadWidgets()
    }

    override func forecastRefreshed() {
        publishLockScreen()
    }

    private func publishLockScreen(opened: Bool = false) {
        let state = isSignedIn ? lockScreenState(
            readings: chartSeries(window: .fourHours),
            sensorActivation: sensorActivation,
            forecast: forecast,
            settings: settings,
            now: now
        ) : nil
        if state != lockScreenStore.load() {
            lockScreenStore.save(state)
            reloadWidgets()
        }
        LiveActivityController.shared.show(state, opened: opened)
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
