import Foundation
import Observation
import SugarbarCore
import SugarbarUI
import WidgetKit

@MainActor
@Observable
final class GlucoseViewModel {
    private(set) var latest: Reading?
    private(set) var sensorActivation: Date?
    private(set) var statusMessage: String?
    private(set) var now = Date()
    private(set) var isSignedIn: Bool
    private(set) var isGlookoSignedIn: Bool
    private(set) var insulinSyncError: String?
    private(set) var meals: [Meal] = []
    private(set) var healthKitError: String?
    private(set) var healthAccess: HealthAccess
    private(set) var forecast: Forecast?
    private(set) var settings: Settings
    private(set) var therapyEstimate: TherapyEstimate?
    private(set) var forecastReview: ForecastReview?
    private(set) var isEstimatingTherapy = false
    private var therapyChangedWhileEstimating = false
    private(set) var calibration: CalibrationReport?
    private(set) var versionScores: [UUID: ForecastScorecard] = [:]
    private(set) var isCalibrating = false
    private(set) var needsEmptyStorageChoice: Bool

    private let storageGate: StoreWriteGate
    private let settingsStore: SettingsStore
    private let credentialStore: CredentialStore
    private let glookoCredentialStore: CredentialStore
    private let graphSnapshotStore: GraphSnapshotStore
    private let client: LibreLinkUpClient
    private let glookoClient: GlookoClient
    private let mealStore: MealStore
    private let historyStore: HistoryStore
    private let forecastLog: ForecastLogStore
    private let mealWriter: HealthKitMealWriter
    private let reloadWidgets: () -> Void
    private let alerter = GlucoseAlerter(allowsTimeSensitive: true)
    private let mealMirrorQueue: MealMirrorQueue
    private var isMirroringMeals = false
    let syncSettings: SyncSettingsStore
    let sync: SyncCoordinator
    private var engine: PollingEngine?
    private var lastDoseFetch: Date?
    private var isSyncingGlooko = false
    private var historyRevision = 0

    init(
        credentialStore: CredentialStore = KeychainStore(),
        glookoCredentialStore: CredentialStore = KeychainStore(servicePrefix: glookoKeychainServicePrefix),
        settingsStore: SettingsStore = IOSStorage.gated.settings,
        graphSnapshotStore: GraphSnapshotStore = UserDefaultsGraphSnapshotStore(),
        client: LibreLinkUpClient = LibreLinkUpClient(transport: URLSessionTransport()),
        glookoClient: GlookoClient = GlookoClient(transport: URLSessionTransport()),
        mealStore: MealStore = IOSStorage.gated.meals,
        historyStore: HistoryStore = IOSStorage.history,
        storageGate: StoreWriteGate = IOSStorage.gated.gate,
        forecastLog: ForecastLogStore = FileForecastLogStore(),
        mealWriter: HealthKitMealWriter = HealthKitMealWriter(),
        reloadWidgets: @escaping () -> Void = { WidgetCenter.shared.reloadAllTimelines() },
        syncSettings: SyncSettingsStore = SyncSettingsStore(),
        syncStateStore: SyncStateStore = FileSyncStateStore(),
        mealMirrorQueue: MealMirrorQueue = MealMirrorQueue()
    ) {
        self.credentialStore = credentialStore
        self.glookoCredentialStore = glookoCredentialStore
        self.settingsStore = settingsStore
        self.settings = settingsStore.load()
        self.graphSnapshotStore = graphSnapshotStore
        self.client = client
        self.glookoClient = glookoClient
        self.mealStore = mealStore
        self.historyStore = historyStore
        self.forecastLog = forecastLog
        self.mealWriter = mealWriter
        self.healthAccess = mealWriter.access
        self.reloadWidgets = reloadWidgets
        self.isSignedIn = (try? credentialStore.loadCredentials()) != nil
        self.isGlookoSignedIn = (try? glookoCredentialStore.loadCredentials()) != nil
        self.meals = mealStore.load()
        self.syncSettings = syncSettings
        self.mealMirrorQueue = mealMirrorQueue
        self.storageGate = storageGate
        self.needsEmptyStorageChoice = !storageGate.isOpen
        // Nothing can be stored while the gate is closed, so Sync waits for the user's choice.
        let syncConfiguration = { storageGate.isOpen ? syncSettings.configuration() : nil }
        let syncEngine = SyncEngine(
            configuration: syncConfiguration,
            stateStore: syncStateStore,
            meals: mealStore,
            history: historyStore,
            settings: settingsStore,
            transport: URLSessionTransport()
        )
        self.sync = SyncCoordinator(engine: syncEngine, isConfigured: { syncConfiguration() != nil })
        syncEngine.mealsWillChange = { mealMirrorQueue.add($0) }
        syncEngine.onRemoteChanges = { [weak self] in self?.applySyncedChanges($0) }
    }

    /// Starts from default Settings and no Meals; with Sync on, the Sync Server's copies come back.
    func startWithEmptyStorage() {
        storageGate.unlock()
        needsEmptyStorageChoice = false
        sync.configurationChanged()
    }

    private func applySyncedChanges(_ changes: SyncAppliedChanges) {
        meals = mealStore.load()
        if changes.history { historyRevision += 1 }
        if changes.settings { settings = settingsStore.load() }
        refreshForecast()
        if !changes.meals.isEmpty || changes.settings { recomputeTherapyEstimate() } else { refreshTherapyEstimateIfDue() }
        reloadWidgets()
        if !changes.meals.isEmpty { Task { await mirrorMeals() } }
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

    var thresholds: Thresholds { settings.thresholds }

    var content: BarContent {
        barContent(latest: latest, sensorActivation: sensorActivation, now: now, thresholds: settings.thresholds)
    }

    func chartSeries(window: HistoryWindow) -> [Reading] {
        _ = historyRevision
        return historyStore.readings(in: window.interval(endingAt: now))
    }

    func chartDoses(window: HistoryWindow) -> [InsulinDose] {
        _ = historyRevision
        return historyStore.doses(in: window.interval(endingAt: now))
    }

    var recentManualDoses: [InsulinDose] {
        _ = historyRevision
        return historyStore.recentManualDoses(now: Date())
    }

    func defaultInsulinName(for kind: InsulinKind) -> String? {
        _ = historyRevision
        return historyStore.latestInsulinName(kind: kind, now: Date())
    }

    func stackingWarning(for draft: DoseDraft) -> StackingWarning? {
        _ = historyRevision
        guard draft.editing == nil else { return nil }
        return stackingWarningFromHistory(
            historyStore,
            meals: meals,
            units: draft.units,
            kind: draft.kind,
            timestamp: draft.timestamp,
            latest: latest,
            settings: settings,
            now: Date()
        )
    }

    func saveManualDose(_ dose: InsulinDose, replacing old: InsulinDose?) {
        if let old { historyStore.replace(old, with: dose) } else { historyStore.append(doses: [dose]) }
        now = Date()
        historyRevision += 1
        refreshForecast()
        sync.localChangeHappened()
    }

    func deleteManualDose(_ dose: InsulinDose) {
        historyStore.delete(dose: dose)
        historyRevision += 1
        refreshForecast()
        sync.localChangeHappened()
    }

    func claudeSnapshot(window: HistoryWindow, includesQuestion: Bool = false) -> String {
        SugarbarCore.claudeSnapshot(
            history: historyStore,
            meals: meals,
            latest: latest,
            sensorActivation: sensorActivation,
            forecast: forecast,
            forecastReview: forecastReview,
            settings: settings,
            suggestions: therapySuggestions,
            window: window,
            includesQuestion: includesQuestion
        )
    }

    func chartMeals(window: HistoryWindow) -> [Meal] {
        SugarbarCore.meals(meals, within: window, of: now)
    }

    func chartForecast(window: HistoryWindow) -> [ForecastPoint] {
        window.isMultiDay ? [] : forecast?.displayPoints ?? []
    }

    /// The settings sheets write straight to the store, so pick their changes up when they close.
    func reloadSettings() {
        settings = settingsStore.load()
        refreshForecast()
        sync.localChangeHappened()
    }

    var therapySuggestions: [TherapySuggestion] {
        settings.visibleSuggestions(therapyEstimate, forecastLearning: forecastReview?.learning)
    }

    func refreshTherapyEstimateIfDue() {
        if let therapyEstimate, Date().timeIntervalSince(therapyEstimate.computedAt) < therapyEstimateInterval { return }
        recomputeTherapyEstimate()
    }

    func recomputeTherapyEstimate() {
        guard !isEstimatingTherapy else {
            therapyChangedWhileEstimating = true
            return
        }
        isEstimatingTherapy = true
        let history = historyStore
        let meals = mealStore.load()
        let settings = settings
        let log = forecastLog
        Task {
            (therapyEstimate, forecastReview) = await Task.detached(priority: .utility) {
                (
                    estimateTherapy(history: history, meals: meals, settings: settings),
                    reviewForecasts(history: history, meals: meals, settings: settings, log: log)
                )
            }.value
            isEstimatingTherapy = false
            if therapyChangedWhileEstimating {
                therapyChangedWhileEstimating = false
                recomputeTherapyEstimate()
            }
        }
    }

    /// Other sheets write the shared store directly, so each change starts from what is stored.
    func acceptSuggestion(_ suggestion: TherapySuggestion) {
        applySettings(settingsStore.load().accepting(suggestion, at: Date()))
        recomputeTherapyEstimate()
    }

    func dismissSuggestion(_ suggestion: TherapySuggestion) {
        applySettings(settingsStore.load().dismissing(suggestion))
    }

    var calibrationProposal: CalibrationProposal? {
        settings.visibleProposal(calibration)
    }

    func refreshCalibrationIfDue() {
        if let calibration, Date().timeIntervalSince(calibration.computedAt) < therapyEstimateInterval { return }
        recalibrate()
    }

    func recalibrate() {
        guard !isCalibrating else { return }
        isCalibrating = true
        let history = historyStore
        let meals = mealStore.load()
        let settings = settings
        let log = forecastLog
        Task {
            (calibration, versionScores) = await Task.detached(priority: .utility) {
                (
                    calibrateForecast(history: history, meals: meals, settings: settings),
                    versionAccuracy(settings: settings, history: history, log: log)
                )
            }.value
            isCalibrating = false
        }
    }

    func approveCalibration(_ proposal: CalibrationProposal) {
        applySettings(settingsStore.load().approving(proposal, at: Date()))
        recalibrate()
        recomputeTherapyEstimate()
    }

    func rejectCalibration(_ proposal: CalibrationProposal) {
        applySettings(settingsStore.load().rejecting(proposal))
    }

    func rollBack(to version: TherapyVersion) {
        applySettings(settingsStore.load().rollingBack(to: version, at: Date()))
        recalibrate()
        recomputeTherapyEstimate()
    }

    func setExcludedDay(_ day: String, reason: ExcludedDay.Reason?) {
        var updated = settingsStore.load()
        updated.therapyLearning.setExcluded(day, reason: reason)
        applySettings(updated)
    }

    func saveTherapy(_ therapy: TherapySettings) {
        applySettings(settingsStore.load().editingTherapy(therapy, at: Date()))
        recomputeTherapyEstimate()
    }

    private func applySettings(_ newSettings: Settings) {
        settings = newSettings
        settingsStore.save(newSettings)
        refreshForecast()
        sync.localChangeHappened()
    }

    func start() {
        guard engine == nil else { return }
        let engine = PollingEngine(planner: PollPlanner(cadence: settings.pollCadence)) { [weak self] in
            await self?.pollOnce() ?? .transientFailure
        }
        self.engine = engine
        Task { await engine.start() }
        sync.appBecameActive()
        healthAccess = mealWriter.access
        if !mealMirrorQueue.pending.isEmpty { Task { await mirrorMeals() } }
    }

    func stop() {
        guard let engine else { return }
        self.engine = nil
        Task { await engine.stop() }
    }

    func signIn(_ credentials: Credentials) {
        try? credentialStore.saveCredentials(credentials)
        try? credentialStore.clearToken()
        statusMessage = nil
        isSignedIn = true
        start()
    }

    func signOut() {
        stop()
        try? credentialStore.clearCredentials()
        try? credentialStore.clearToken()
        latest = nil
        sensorActivation = nil
        forecast = nil
        statusMessage = nil
        isSignedIn = false
        graphSnapshotStore.save(GraphSnapshot(latest: nil, history: [], sensorActivation: nil))
        reloadWidgets()
    }

    func signInGlooko(_ credentials: Credentials) {
        try? glookoCredentialStore.saveCredentials(credentials)
        isGlookoSignedIn = true
        insulinSyncError = nil
        lastDoseFetch = nil
        Task { await refreshDoses() }
    }

    func signOutGlooko() {
        try? glookoCredentialStore.clearCredentials()
        isGlookoSignedIn = false
        insulinSyncError = nil
        lastDoseFetch = nil
    }

    var doseCoverage: DoseCoverage {
        _ = historyRevision
        let now = Date()
        return SugarbarCore.doseCoverage(historyStore.doses(in: now.addingTimeInterval(-7 * 86400)...now), now: now)
    }

    func doseSuggestion(carbs: Double) -> DoseSuggestion {
        suggestDose(DoseSuggestionInput(
            carbsGrams: carbs,
            therapy: settings.therapy,
            dosing: settings.dosing,
            thresholds: settings.thresholds,
            latest: latest,
            sensorActivation: sensorActivation,
            insulinOnBoard: forecast?.insulinOnBoard,
            now: Date()
        ))
    }

    /// Only eaten Meals reach Apple Health; a plan turned into the eaten Meal is written then.
    func saveMeal(_ meal: Meal) async {
        let wasEaten = meals.contains { $0.id == meal.id && $0.isEaten }
        if meal.isEaten || wasEaten { mealMirrorQueue.add([meal.id]) }
        meals = mealStore.upsert(meal)
        refreshForecast()
        sync.localChangeHappened()
        await mirrorMeals()
    }

    @discardableResult
    func authorizeHealth() async -> HealthAccess {
        healthAccess = await mealWriter.authorize()
        if healthAccess != .allowed { healthKitError = nil }
        return healthAccess
    }

    func deleteMeal(_ meal: Meal) async {
        if meal.isEaten { mealMirrorQueue.add([meal.id]) }
        meals = mealStore.delete(id: meal.id)
        refreshForecast()
        sync.localChangeHappened()
        await mirrorMeals()
    }

    /// Background refreshes skip Glooko: nothing in the widget shows doses, and the task budget is tight.
    @discardableResult
    func pollOnce(includingInsulin: Bool = true) async -> PollOutcome {
        now = Date()
        settings = settingsStore.load()
        let outcome = await pollGlucose()
        refreshForecast()
        await alerter.evaluate(latest: latest, sensorActivation: sensorActivation, forecast: forecast, now: now)
        if includingInsulin {
            for meal in mealPlansNowEaten(meals, now: now) { await saveMeal(meal) }
            if case .success = outcome { sync.pollSucceeded() }
            Task { await refreshDosesIfDue() }
            refreshTherapyEstimateIfDue()
        }
        return outcome
    }

    private func pollGlucose() async -> PollOutcome {
        guard let credentials = try? credentialStore.loadCredentials() else {
            statusMessage = "Sign in to see your glucose"
            return .transientFailure
        }
        do {
            let snapshot = try await client.fetchGraph(
                email: credentials.email,
                password: credentials.password,
                preferredPatientId: settings.selectedPatientId
            )
            latest = snapshot.latest
            historyStore.append(readings: [snapshot.latest].compactMap(\.self) + snapshot.history)
            historyRevision += 1
            sensorActivation = snapshot.sensorActivation
            statusMessage = nil
            graphSnapshotStore.save(snapshot)
            reloadWidgets()
            return .success(readingAt: snapshot.latest?.timestamp ?? now)
        } catch {
            logDiagnostic("poll", error)
            statusMessage = error.sugarbarMessage
            if case LibreLinkUpError.rateLimited = error { return .rateLimited }
            return .transientFailure
        }
    }

    private func refreshDosesIfDue() async {
        guard isGlookoSignedIn else { return }
        if let lastDoseFetch, now.timeIntervalSince(lastDoseFetch) < doseRefreshInterval { return }
        await refreshDoses()
    }

    private func refreshDoses() async {
        guard let credentials = try? glookoCredentialStore.loadCredentials(), !isSyncingGlooko else { return }
        isSyncingGlooko = true
        lastDoseFetch = Date()
        do {
            try await syncGlookoHistory(client: glookoClient, store: historyStore, credentials: credentials)
            insulinSyncError = nil
        } catch {
            logDiagnostic("glooko", error)
            insulinSyncError = error.sugarbarMessage
        }
        isSyncingGlooko = false
        historyRevision += 1
        refreshForecast()
    }

    private func refreshForecast() {
        forecast = forecastFromHistory(
            historyStore,
            meals: meals,
            sensorActivation: sensorActivation,
            settings: settings,
            now: now
        )
        recordForecast(forecast, history: historyStore, meals: meals, settings: settings, log: forecastLog, now: now)
    }
}
