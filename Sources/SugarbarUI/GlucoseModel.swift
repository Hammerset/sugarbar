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
    private var isLearningFoods = false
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
    /// The Claude Review the user asked for, if any. Only the chart and its explanation read it: alerts, the widget
    /// and the Suggested Dose use `forecast`.
    public private(set) var claudeReview: ClaudeReviewState = .none
    /// The Sync Server has an Anthropic key, so a review can be asked for.
    public private(set) var claudeReviewIsAvailable = false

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
    private let claudeReviewLog: ClaudeReviewLog
    private let syncTransport: HTTPTransport
    /// The question being asked. Signing out clears it, so a late answer is dropped.
    @ObservationIgnored private var claudeReviewRequest: UUID?
    @ObservationIgnored private var claudeReviewCheck: (configuration: SyncConfiguration, at: Date)?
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
        syncStateStore: SyncStateStore = FileSyncStateStore(),
        syncTransport: HTTPTransport = URLSessionTransport(),
        claudeReviewLog: ClaudeReviewLog = ClaudeReviewLog()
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
        self.syncTransport = syncTransport
        self.claudeReviewLog = claudeReviewLog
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
            transport: syncTransport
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

    /// Through the end of the Forecast shown, or up to now without one.
    public func chartInsulinActivity(window: HistoryWindow) -> [InsulinActivityPoint] {
        guard !window.isMultiDay else { return [] }
        _ = historyRevision
        return insulinActivityFromHistory(
            historyStore,
            therapy: settings.therapy,
            from: window.interval(endingAt: now).lowerBound,
            to: max(now, chartForecast(window: window).last?.date ?? now),
            now: now
        )
    }

    /// The reviewed curve, drawn beside the default one.
    public func chartReviewedForecast(window: HistoryWindow) -> [ForecastPoint] {
        guard !window.isMultiDay, case let .shown(review, forecast) = claudeReview, !review.changesNothing else { return [] }
        return forecast.displayPoints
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
        return SugarbarCore.doseCoverage(historyStore.doses(in: now.addingTimeInterval(-7 * 86400)...now), pens: historyStore.pens(), now: now)
    }

    // MARK: Pens

    /// The pens sugarbar scans itself.
    public var pens: [Pen] {
        _ = historyRevision
        return historyStore.pens()
    }

    /// Everything scanned from a pen, newest first, with what is left out.
    public func scannedDoses(serial: String, since: Date) -> [InsulinDose] {
        _ = historyRevision
        return historyStore.scannedDoses(serial: serial, since: since)
    }

    /// Everything read from any pen, for the questions about it.
    public var allScannedDoses: [InsulinDose] {
        _ = historyRevision
        return historyStore.allDoses().filter(\.isScanned)
    }

    /// What a scan would change. Nothing is saved until `importPen`.
    public func penImport(of reading: PenReading, pen: Pen, isFirstScan: Bool) -> PenImport {
        historyStore.penImport(of: reading, pen: pen, isFirstScan: isFirstScan)
    }

    /// Local first: the Doses are in the graph and the Forecast at once, and Sync sends them on in the background.
    public func importPen(_ penImport: PenImport) {
        historyStore.commit(penImport)
        scannedDosesChanged()
    }

    public func setLeftOut(_ isLeftOut: Bool, scannedDoseId id: String) {
        historyStore.setLeftOut(isLeftOut, scannedDoseId: id)
        scannedDosesChanged()
    }

    public func updatePen(_ pen: Pen, name: String, kind: InsulinKind, insulinName: String?, includingDoses: Bool) {
        historyStore.update(pen: pen, name: name, kind: kind, insulinName: insulinName, includingDoses: includingDoses)
        scannedDosesChanged()
    }

    private func scannedDosesChanged() {
        now = Date()
        historyRevision += 1
        refreshForecast()
        sync.localChangeHappened()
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

    public func saveContextNote(_ note: ContextNote) {
        contextNotes = noteStore.upsert(note)
        personalContextChanged()
    }

    public func deleteContextNote(_ note: ContextNote) {
        contextNotes = noteStore.delete(id: note.id)
        personalContextChanged()
    }

    private func personalContextChanged() {
        sync.localChangeHappened()
        learnFromFoods()
    }

    public func learnFromFoods() {
        guard !isLearningFoods else {
            foodsChangedWhileLearning = true
            return
        }
        guard !foods.isEmpty else { return foodLearning = [:] }
        isLearningFoods = true
        Task {
            foodLearning = await learnedFoods(priority: .utility)
            isLearningFoods = false
            if foodsChangedWhileLearning {
                foodsChangedWhileLearning = false
                learnFromFoods()
            }
        }
    }

    private func learnedFoods(priority: TaskPriority) async -> [UUID: FoodLearning] {
        let history = historyStore
        let (foods, meals, notes, settings) = (foods, meals, contextNotes, settings)
        return await Task.detached(priority: priority) {
            learnFoods(foods, in: FoodResponseData(history: history, meals: meals, notes: notes, settings: settings, now: Date()))
        }.value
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
        claudeReview = .none
        claudeReviewRequest = nil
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
            Task { await checkClaudeReviewAvailability() }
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
            now: now
        )
        recordForecast(forecast, history: historyStore, meals: meals, settings: settings, log: forecastLog, now: now)
        refreshClaudeReview()
        forecastRefreshed()
    }

    // MARK: Claude Review

    /// Why Claude cannot be asked now; nil when it can.
    public var claudeReviewObstacle: String? {
        SugarbarCore.claudeReviewObstacle(
            latest: latest, sensorActivation: sensorActivation, forecast: forecast, therapy: settings.therapy, now: now
        )
    }

    public var claudeReviewScore: ClaudeReviewScore? {
        _ = historyRevision
        return scoreClaudeReviews(claudeReviewLog.entries, history: historyStore, now: now)
    }

    /// Sends what matters for the next hours to Claude through the Sync Server. Only ever called by the user's tap.
    public func askClaudeForReview() async {
        guard claudeReview != .asking else { return }
        now = Date()
        refreshForecast()
        if let obstacle = claudeReviewObstacle { return claudeReview = .failed(obstacle) }
        guard let configuration = syncSettings.configuration() else {
            return claudeReview = .failed("Set up Sync to ask Claude.")
        }
        claudeReview = .asking
        let id = UUID()
        claudeReviewRequest = id
        // `foodLearning` can be older than the Readings that have synced since.
        foodLearning = await learnedFoods(priority: .userInitiated)
        guard claudeReviewRequest == id else { return }
        guard let forecast else { return claudeReview = .failed("There is no Forecast to review now.") }
        let question = claudeReviewQuestion(
            history: historyStore, meals: meals, forecast: forecast, settings: settings,
            foods: foods, foodLearning: foodLearning, notes: contextNotes, now: now
        )
        do {
            let answer = try await SyncClient(configuration: configuration, transport: syncTransport).claudeReview(question.request)
            guard claudeReviewRequest == id else { return }
            now = Date()
            showClaudeReview(ClaudeReview(answer, to: question))
        } catch {
            guard claudeReviewRequest == id else { return }
            logDiagnostic("claude review", error)
            claudeReview = .failed(claudeReviewFailure(error))
        }
    }

    public func dismissClaudeReview() {
        if claudeReview != .asking { claudeReview = .none }
    }

    private func showClaudeReview(_ review: ClaudeReview) {
        guard review.isCurrent(history: historyStore, meals: meals, settings: settings, now: now) else {
            return claudeReview = .failed("Something changed while Claude was looking, so its review no longer fits. Ask again.")
        }
        guard let forecast, let reviewed = reviewedForecast(review) else {
            return claudeReview = .failed(claudeReviewObstacle ?? "There is no Forecast to review now.")
        }
        claudeReview = .shown(review, reviewed)
        if let entry = ClaudeReviewLogEntry(review, standard: forecast, reviewed: reviewed) { claudeReviewLog.append(entry) }
    }

    /// Follows new Readings, and drops the review once it no longer fits.
    private func refreshClaudeReview() {
        guard case let .shown(review, _) = claudeReview else { return }
        guard now.timeIntervalSince(review.askedAt) < claudeReviewLifetime else {
            return claudeReview = .failed("Claude's review was half an hour old and is no longer shown.")
        }
        guard review.isCurrent(history: historyStore, meals: meals, settings: settings, now: now) else {
            return claudeReview = .failed("Insulin, meals or settings changed after Claude's review, so it is no longer shown.")
        }
        guard forecast != nil, let reviewed = reviewedForecast(review) else {
            return claudeReview = .failed(claudeReviewObstacle ?? "There is no Forecast to review now.")
        }
        claudeReview = .shown(review, reviewed)
    }

    private func reviewedForecast(_ review: ClaudeReview) -> Forecast? {
        review.forecast(history: historyStore, meals: meals, sensorActivation: sensorActivation, settings: settings, now: now)
    }

    /// Asks the server at most every 10 minutes whether it can reach Claude.
    public func checkClaudeReviewAvailability() async {
        guard let configuration = syncSettings.configuration() else {
            claudeReviewCheck = nil
            claudeReviewIsAvailable = false
            return
        }
        if let last = claudeReviewCheck, last.configuration == configuration, Date().timeIntervalSince(last.at) < 600 { return }
        claudeReviewCheck = (configuration, Date())
        do {
            claudeReviewIsAvailable = try await SyncClient(configuration: configuration, transport: syncTransport).claudeReviewIsAvailable()
        } catch {
            claudeReviewCheck = nil
        }
    }

    private func applySyncedChanges(_ changes: SyncAppliedChanges) {
        meals = mealStore.load()
        foods = foodStore.load()
        contextNotes = noteStore.load()
        if changes.history { historyRevision += 1 }
        if changes.settings { settings = settingsStore.load() }
        refreshForecast()
        if !changes.meals.isEmpty || changes.settings { recomputeTherapyEstimate() } else { refreshTherapyEstimateIfDue() }
        if changes.personal || !changes.meals.isEmpty || changes.settings { learnFromFoods() }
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

    /// Called when the Forecast was made again: after a poll, a change to a Dose, Meal or setting, or a sync.
    open func forecastRefreshed() {}
}
