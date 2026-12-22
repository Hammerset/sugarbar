import Foundation
import Observation
import SugarbarCore

/// The state behind both apps: stores, polling, Doses, Meals, Forecast, therapy and Sync.
/// A platform adds its extras by overriding the hooks at the bottom.
@MainActor
@Observable
open class GlucoseModel {
    public struct Platform: Sendable {
        public var signedOutMessage: String
        /// The menu bar keeps polling without a LibreLinkUp account; the phone shows its sign-in screen instead.
        public var pollsWhileSignedOut: Bool

        public init(signedOutMessage: String, pollsWhileSignedOut: Bool) {
            self.signedOutMessage = signedOutMessage
            self.pollsWhileSignedOut = pollsWhileSignedOut
        }
    }

    public private(set) var latest: Reading?
    public private(set) var sensorActivation: Date?
    public private(set) var statusMessage: String?
    public private(set) var now = Date()
    public private(set) var settings: Settings
    public private(set) var isSignedIn: Bool
    public private(set) var availableConnections: [Connection] = []
    public private(set) var meals: [Meal]
    public private(set) var foods: [Food]
    public private(set) var contextNotes: [ContextNote]
    /// How glucose went after each Food, from History; empty until worked out.
    public private(set) var foodLearning: [UUID: FoodLearning] = [:]
    @ObservationIgnored private var isLearningFoods = false
    @ObservationIgnored private var foodsChangedWhileLearning = false
    public private(set) var forecast: Forecast?
    public private(set) var therapyEstimate: TherapyEstimate?
    public private(set) var forecastReview: ForecastReview?
    public private(set) var isEstimatingTherapy = false
    private var therapyChangedWhileEstimating = false
    public private(set) var calibration: CalibrationReport?
    public private(set) var versionScores: [UUID: ForecastScorecard] = [:]
    public private(set) var isCalibrating = false
    public private(set) var needsEmptyStorageChoice: Bool

    public let syncSettings: SyncSettingsStore
    public let sync: SyncCoordinator

    private let platform: Platform
    private let credentialStore: CredentialStore
    private let settingsStore: SettingsStore
    private let mealStore: MealStore
    private let foodStore: FoodStore
    private let noteStore: ContextNoteStore
    private let historyStore: HistoryStore
    private let storageGate: StoreWriteGate
    private let graphSnapshotStore: GraphSnapshotStore
    private let forecastLog: ForecastLogStore
    private let client: LibreLinkUpClient
    private let alerter: GlucoseAlerter?
    private var engine: PollingEngine?
    private var historyRevision = 0
    @ObservationIgnored private var pollInFlight: Task<PollOutcome, Never>?

    public init(
        platform: Platform,
        settingsStore: SettingsStore,
        mealStore: MealStore,
        foodStore: FoodStore,
        noteStore: ContextNoteStore,
        historyStore: HistoryStore,
        storageGate: StoreWriteGate,
        alerter: GlucoseAlerter?,
        credentialStore: CredentialStore = KeychainStore(),
        graphSnapshotStore: GraphSnapshotStore = UserDefaultsGraphSnapshotStore(),
        forecastLog: ForecastLogStore = FileForecastLogStore(),
        client: LibreLinkUpClient = LibreLinkUpClient(transport: URLSessionTransport()),
        syncSettings: SyncSettingsStore = SyncSettingsStore(),
        syncStateStore: SyncStateStore = FileSyncStateStore()
    ) {
        self.platform = platform
        self.credentialStore = credentialStore
        self.settingsStore = settingsStore
        self.mealStore = mealStore
        self.foodStore = foodStore
        self.noteStore = noteStore
        self.historyStore = historyStore
        self.storageGate = storageGate
        self.graphSnapshotStore = graphSnapshotStore
        self.forecastLog = forecastLog
        self.client = client
        self.alerter = alerter
        self.settings = settingsStore.load()
        self.meals = mealStore.load()
        self.foods = foodStore.load()
        self.contextNotes = noteStore.load()
        self.isSignedIn = Self.credentials(in: credentialStore, service: "LIBRE") != nil
        self.needsEmptyStorageChoice = !storageGate.isOpen
        self.syncSettings = syncSettings
        // Nothing can be stored while the gate is closed, so Sync waits for the user's choice.
        let syncConfiguration = { storageGate.isOpen ? syncSettings.configuration() : nil }
        let syncEngine = SyncEngine(
            configuration: syncConfiguration,
            stateStore: syncStateStore,
            meals: mealStore,
            foods: foodStore,
            notes: noteStore,
            history: historyStore,
            settings: settingsStore,
            transport: URLSessionTransport()
        )
        self.sync = SyncCoordinator(engine: syncEngine, isConfigured: { syncConfiguration() != nil })
        syncEngine.mealsWillChange = { [weak self] in self?.syncedMealsWillChange($0) }
        syncEngine.onRemoteChanges = { [weak self] in self?.applySyncedChanges($0) }
    }

    public var thresholds: Thresholds { settings.thresholds }

    public var content: BarContent {
        barContent(latest: latest, sensorActivation: sensorActivation, now: now, thresholds: settings.thresholds)
    }

    public func chartSeries(window: HistoryWindow) -> [Reading] {
        _ = historyRevision
        return historyStore.readings(in: window.interval(endingAt: now))
    }

    public func chartDoses(window: HistoryWindow) -> [InsulinDose] {
        _ = historyRevision
        return historyStore.doses(in: window.interval(endingAt: now))
    }

    public func chartMeals(window: HistoryWindow) -> [Meal] {
        SugarbarCore.meals(meals, within: window, of: now)
    }

    public func chartForecast(window: HistoryWindow) -> [ForecastPoint] {
        window.isMultiDay ? [] : forecast?.displayPoints ?? []
    }

    public func claudeSnapshot(window: HistoryWindow, includesQuestion: Bool = false) -> String {
        SugarbarCore.claudeSnapshot(
            history: historyStore,
            meals: meals,
            latest: latest,
            sensorActivation: sensorActivation,
            forecast: forecast,
            forecastReview: forecastReview,
            settings: settings,
            foods: foods,
            foodLearning: foodLearning,
            notes: contextNotes,
            suggestions: therapySuggestions,
            window: window,
            includesQuestion: includesQuestion
        )
    }

    public var recentManualDoses: [InsulinDose] {
        _ = historyRevision
        return historyStore.recentManualDoses(now: Date())
    }

    public func defaultInsulinName(for kind: InsulinKind) -> String? {
        _ = historyRevision
        return historyStore.latestInsulinName(kind: kind, now: Date())
    }

    public func stackingWarning(for draft: DoseDraft) -> StackingWarning? {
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

    public func saveManualDose(_ dose: InsulinDose, replacing old: InsulinDose?) {
        if let old { historyStore.replace(old, with: dose) } else { historyStore.append(doses: [dose]) }
        now = Date()
        historyRevision += 1
        refreshForecast()
        sync.localChangeHappened()
    }

    public func deleteManualDose(_ dose: InsulinDose) {
        historyStore.delete(dose: dose)
        historyRevision += 1
        refreshForecast()
        sync.localChangeHappened()
    }

    public var doseCoverage: DoseCoverage {
        _ = historyRevision
        let now = Date()
        return SugarbarCore.doseCoverage(historyStore.doses(in: now.addingTimeInterval(-7 * 86400)...now), now: now)
    }

    public func doseSuggestion(carbs: Double) -> DoseSuggestion {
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

    open func saveMeal(_ meal: Meal) {
        meals = mealStore.upsert(meal)
        now = Date()
        refreshForecast()
        sync.localChangeHappened()
    }

    open func deleteMeal(_ meal: Meal) {
        meals = mealStore.delete(id: meal.id)
        refreshForecast()
        sync.localChangeHappened()
    }

    /// The Food with `id` as saved; the caller has checked `validationError`.
    public func saveFood(_ food: Food) {
        foods = foodStore.upsert(food)
        personalContextChanged()
    }

    /// Meals keep what they logged with it.
    public func deleteFood(_ food: Food) {
        foods = foodStore.delete(id: food.id)
        personalContextChanged()
    }

    public func approveFoodAdjustment(_ adjustment: FoodAdjustment, for food: Food) {
        setFoodAdjustment(adjustment, for: food)
    }

    public func removeFoodAdjustment(from food: Food) {
        setFoodAdjustment(nil, for: food)
    }

    /// Applied to the Food as stored, so approving never undoes an edit made elsewhere meanwhile.
    private func setFoodAdjustment(_ adjustment: FoodAdjustment?, for food: Food) {
        guard var stored = foodStore.load().first(where: { $0.id == food.id }) else { return }
        stored.adjustment = adjustment
        saveFood(stored)
    }

    public func saveContextNote(_ note: ContextNote) {
        contextNotes = noteStore.upsert(note)
        personalContextChanged()
    }

    public func deleteContextNote(_ note: ContextNote) {
        contextNotes = noteStore.delete(id: note.id)
        personalContextChanged()
    }

    private func personalContextChanged() {
        now = Date()
        refreshForecast()
        sync.localChangeHappened()
        learnFromFoods()
    }

    /// What the approved adjustment, if any, would do to a Meal like this one.
    public func foodEffect(on meal: Meal) -> FoodEffect? {
        foodEffects([meal], foods: foods, settings: settings)[meal.id]
    }

    public func learnFromFoods() {
        guard !isLearningFoods else {
            foodsChangedWhileLearning = true
            return
        }
        guard !foods.isEmpty else { return foodLearning = [:] }
        isLearningFoods = true
        let history = historyStore
        let (foods, meals, notes, settings) = (foods, meals, contextNotes, settings)
        Task {
            foodLearning = await Task.detached(priority: .utility) {
                learnFoods(foods, in: FoodResponseData(history: history, meals: meals, notes: notes, settings: settings, now: Date()))
            }.value
            isLearningFoods = false
            if foodsChangedWhileLearning {
                foodsChangedWhileLearning = false
                learnFromFoods()
            }
        }
    }

    /// The only way Settings are written. The change is applied to what is stored, not to the copy a view
    /// has been showing, so a save touches only the sections it sets and never undoes a synced one.
    public func updateSettings(_ change: (inout Settings) -> Void) {
        // While the gate is closed nothing is stored, so the copy in memory is the only one there is.
        var updated = storageGate.isOpen ? settingsStore.load() : settings
        let before = updated
        change(&updated)
        settings = updated
        settingsStore.save(updated)
        refreshForecast()
        sync.localChangeHappened()
        let pollingChanged = updated.pollCadence != before.pollCadence
            || updated.selectedPatientId != before.selectedPatientId
        if pollingChanged, engine != nil { restart() }
    }

    public var needsDisclaimer: Bool { !settings.disclaimerAcknowledged }

    public func acknowledgeDisclaimer() {
        updateSettings { $0.disclaimerAcknowledged = true }
    }

    /// Starts from default Settings and no Meals; with Sync on, the Sync Server's copies come back.
    public func startWithEmptyStorage() {
        storageGate.unlock()
        needsEmptyStorageChoice = false
        sync.configurationChanged()
    }

    public var therapySuggestions: [TherapySuggestion] {
        settings.visibleSuggestions(therapyEstimate, forecastLearning: forecastReview?.learning)
    }

    public func refreshTherapyEstimateIfDue() {
        if let therapyEstimate, Date().timeIntervalSince(therapyEstimate.computedAt) < therapyEstimateInterval { return }
        recomputeTherapyEstimate()
    }

    public func recomputeTherapyEstimate() {
        learnFromFoods()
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

    public func saveTherapy(_ therapy: TherapySettings) {
        updateSettings { $0 = $0.editingTherapy(therapy, at: Date()) }
        recomputeTherapyEstimate()
    }

    public func acceptSuggestion(_ suggestion: TherapySuggestion) {
        updateSettings { $0 = $0.accepting(suggestion, at: Date()) }
        recomputeTherapyEstimate()
    }

    public func dismissSuggestion(_ suggestion: TherapySuggestion) {
        updateSettings { $0 = $0.dismissing(suggestion) }
    }

    public var calibrationProposal: CalibrationProposal? {
        settings.visibleProposal(calibration)
    }

    public func refreshCalibrationIfDue() {
        if let calibration, Date().timeIntervalSince(calibration.computedAt) < therapyEstimateInterval { return }
        recalibrate()
    }

    public func recalibrate() {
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

    public func approveCalibration(_ proposal: CalibrationProposal) {
        updateSettings { $0 = $0.approving(proposal, at: Date()) }
        recalibrate()
        recomputeTherapyEstimate()
    }

    public func rejectCalibration(_ proposal: CalibrationProposal) {
        updateSettings { $0 = $0.rejecting(proposal) }
    }

    public var therapyProposal: TherapyProposal? { settings.visibleTherapyProposal }

    public func approveTherapyProposal(_ proposal: TherapyProposal) {
        updateSettings { $0 = $0.approvingTherapyProposal(proposal, at: Date()) }
        recalibrate()
        recomputeTherapyEstimate()
    }

    public func rejectTherapyProposal(_ proposal: TherapyProposal) {
        updateSettings { $0 = $0.rejectingTherapyProposal(proposal, at: Date()) }
    }

    public func rollBack(to version: TherapyVersion) {
        updateSettings { $0 = $0.rollingBack(to: version, at: Date()) }
        recalibrate()
        recomputeTherapyEstimate()
    }

    public func setExcludedDay(_ day: String, reason: ExcludedDay.Reason?) {
        updateSettings { $0.therapyLearning.setExcluded(day, reason: reason) }
    }

    public var accountEmail: String? { libreCredentials()?.email }

    public func signIn(_ credentials: Credentials) {
        try? credentialStore.saveCredentials(credentials)
        try? credentialStore.clearToken()
        availableConnections = []
        statusMessage = nil
        isSignedIn = true
        stop()
        start()
    }

    public func signOut() {
        try? credentialStore.clearCredentials()
        try? credentialStore.clearToken()
        latest = nil
        sensorActivation = nil
        forecast = nil
        availableConnections = []
        isSignedIn = libreCredentials() != nil
        if platform.pollsWhileSignedOut {
            statusMessage = platform.signedOutMessage
        } else {
            stop()
            statusMessage = nil
        }
        graphSnapshotStore.save(GraphSnapshot(latest: nil, history: [], sensorActivation: nil))
        glucoseSnapshotChanged()
    }


    @discardableResult
    public func loadConnections() async throws -> [Connection] {
        guard let credentials = libreCredentials() else {
            throw LibreLinkUpError.authenticationFailed
        }
        let connections = try await client.connections(email: credentials.email, password: credentials.password)
        availableConnections = connections
        return connections
    }

    open func start() {
        if engine == nil { startEngine() }
        sync.appBecameActive()
    }

    public func stop() {
        guard let engine else { return }
        self.engine = nil
        Task { await engine.stop() }
    }

    /// Background refreshes skip Meal Plans and Sync: the widget shows none of them, and the task budget is tight.
    /// A call made while a poll is running waits for that poll, so one Reading is fetched and alerted on once.
    @discardableResult
    public func pollOnce(includingInsulin: Bool = true) async -> PollOutcome {
        if let pollInFlight { return await pollInFlight.value }
        let poll = Task { await poll(includingInsulin: includingInsulin) }
        pollInFlight = poll
        let outcome = await withTaskCancellationHandler { await poll.value } onCancel: { poll.cancel() }
        pollInFlight = nil
        return outcome
    }

    /// Runs just before each alert evaluation.
    open func prepareAlerts() async {}

    private func poll(includingInsulin: Bool) async -> PollOutcome {
        now = Date()
        if storageGate.isOpen {
            settings = settingsStore.load()
            meals = mealStore.load()
            foods = foodStore.load()
            contextNotes = noteStore.load()
        }
        if includingInsulin {
            for meal in mealPlansNowEaten(meals, now: now) { saveMeal(meal) }
        }
        let outcome = await pollGlucose()
        refreshForecast()
        if includingInsulin, case .success = outcome { sync.pollSucceeded() }
        await prepareAlerts()
        await alerter?.evaluate(latest: latest, sensorActivation: sensorActivation, forecast: forecast, now: now)
        if includingInsulin {
            refreshTherapyEstimateIfDue()
        }
        return outcome
    }

    private func pollGlucose() async -> PollOutcome {
        guard let credentials = libreCredentials() else {
            statusMessage = platform.signedOutMessage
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
            glucoseSnapshotChanged()
            return .success(readingAt: snapshot.latest?.timestamp ?? now)
        } catch {
            logDiagnostic("poll", error)
            statusMessage = error.sugarbarMessage
            if case LibreLinkUpError.rateLimited = error { return .rateLimited }
            return .transientFailure
        }
    }

    private func refreshForecast() {
        forecast = forecastFromHistory(
            historyStore,
            meals: meals,
            sensorActivation: sensorActivation,
            settings: settings,
            now: now,
            foods: foods
        )
        recordForecast(forecast, history: historyStore, meals: meals, settings: settings, log: forecastLog, now: now)
    }

    private func applySyncedChanges(_ changes: SyncAppliedChanges) {
        meals = mealStore.load()
        foods = foodStore.load()
        contextNotes = noteStore.load()
        if changes.history { historyRevision += 1 }
        if changes.settings { settings = settingsStore.load() }
        refreshForecast()
        if !changes.meals.isEmpty || changes.settings { recomputeTherapyEstimate() } else { refreshTherapyEstimateIfDue() }
        if changes.personal { learnFromFoods() }
        syncedChangesApplied(changes)
    }

    private func startEngine() {
        let engine = PollingEngine(planner: PollPlanner(cadence: settings.pollCadence)) { [weak self] in
            await self?.pollOnce() ?? .transientFailure
        }
        self.engine = engine
        Task { await engine.start() }
    }

    private func restart() {
        stop()
        startEngine()
    }

    private func libreCredentials() -> Credentials? {
        Self.credentials(in: credentialStore, service: "LIBRE")
    }

    private static func credentials(in store: CredentialStore, service: String) -> Credentials? {
        Credentials.fromEnvironment(service: service) ?? (try? store.loadCredentials())
    }

    /// Called before Sync changes the stored Meals with these ids.
    open func syncedMealsWillChange(_ ids: [UUID]) {}

    open func syncedChangesApplied(_ changes: SyncAppliedChanges) {}

    /// Called after the snapshot the widget reads was replaced.
    open func glucoseSnapshotChanged() {}
}
