import Foundation
import Synchronization
import Testing

import SugarbarCore
@testable import SugarbarUI

private struct TestCredentials: CredentialStore {
    func loadCredentials() -> Credentials? { Credentials(email: "test@example.com", password: "made-up") }
    func saveCredentials(_ credentials: Credentials) {}
    func clearCredentials() {}
    func loadToken() -> String? { "made-up" }
    func saveToken(_ token: String) {}
    func clearToken() {}
}

/// LibreLinkUp with a steady 7.0, answering nothing real.
private struct SteadyGlucose: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "MM/dd/yyyy h:mm:ss a"
        func point(_ minutesAgo: Int) -> String {
            #"{"FactoryTimestamp":"\#(format.string(from: Date().addingTimeInterval(Double(-minutesAgo) * 60)))","ValueInMgPerDl":126,"TrendArrow":3}"#
        }
        let path = request.url!.path
        let data = if path.hasSuffix("/graph") {
            #"{"connection":{"glucoseMeasurement":\#(point(0))},"graphData":[\#((1...120).map(point).joined(separator: ","))]}"#
        } else if path.hasSuffix("/connections") {
            #"[{"patientId":"p","firstName":"Test","lastName":"Person"}]"#
        } else {
            #"{"authTicket":{"token":"t","expires":4000000000},"user":{"id":"u"}}"#
        }
        return HTTPResponse(status: 200, body: Data(#"{"status":0,"data":\#(data)}"#.utf8), url: request.url!)
    }
}

/// The Sync Server's review route. `beforeAnswer` runs while the app waits.
private final class ReviewServer: HTTPTransport {
    let status: Int
    let beforeAnswer: @Sendable () async -> Void
    let asked = Mutex<[ClaudeReviewRequest]>([])

    init(status: Int = 200, beforeAnswer: @escaping @Sendable () async -> Void = {}) {
        self.status = status
        self.beforeAnswer = beforeAnswer
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        guard request.url!.path == "/v1/forecast/review" else { throw URLError(.cannotConnectToHost) }
        if request.httpMethod == "GET" { return HTTPResponse(status: 200, body: Data(#"{"available":true}"#.utf8), url: request.url!) }
        let question = try JSONDecoder().decode(ClaudeReviewRequest.self, from: request.httpBody!)
        asked.withLock { $0.append(question) }
        await beforeAnswer()
        let body = status == 200
            ? try JSONEncoder().encode(ClaudeReviewAnswer(summary: "Slower", meals: [.init(meal: "M1", speed: .slow, reason: "Fatty", evidence: "e")]))
            : Data(#"{"error":"Claude is busy."}"#.utf8)
        return HTTPResponse(status: status, body: body, url: request.url!)
    }
}

@MainActor
@Suite final class ClaudeReviewModelTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "sugarbar.review.\(UUID().uuidString)")
    private let history = InMemoryHistoryStore()
    private let food = Food(name: "Porridge", basis: .portion, nutrients: Nutrients(carbsGrams: 45), createdAt: Date(timeIntervalSince1970: 0))

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func meal(daysAgo: Double) -> Meal {
        Meal(
            timestamp: Date().addingTimeInterval(-daysAgo * 86400 - 1800), carbsGrams: 45, summary: "Porridge",
            foods: [MealFood(foodId: food.id, name: food.name, amount: FoodAmount(1, .portion), nutrients: food.nutrients)]
        )
    }

    private func makeModel(_ server: some HTTPTransport) async -> GlucoseModel {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: directory.appending(path: "defaults").path)!
        var settings = Settings.default
        settings.therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)
        let store = InMemorySettingsStore()
        store.save(settings)
        let meals = InMemoryMealStore()
        meals.save([meal(daysAgo: 3), meal(daysAgo: 0)])
        let foods = FoodStore()
        foods.save([food])
        let syncSettings = SyncSettingsStore(defaults: defaults, tokenStore: TestCredentials())
        try? syncSettings.save(serverURL: URL(string: "http://localhost:1")!, token: nil)
        let model = GlucoseModel(
            platform: .init(signedOutMessage: "Signed out", pollsWhileSignedOut: false),
            settingsStore: store, mealStore: meals, foodStore: foods, noteStore: ContextNoteStore(), historyStore: history,
            storageGate: StoreWriteGate(), alerter: nil, credentialStore: TestCredentials(),
            graphSnapshotStore: UserDefaultsGraphSnapshotStore(defaults: defaults),
            forecastLog: FileForecastLogStore(directory: directory.appending(path: "forecasts")),
            client: LibreLinkUpClient(transport: SteadyGlucose()),
            syncSettings: syncSettings, syncStateStore: InMemorySyncStateStore(), syncTransport: server,
            claudeReviewLog: ClaudeReviewLog(file: directory.appending(path: "reviews.json"))
        )
        _ = await model.pollOnce()
        return model
    }

    @Test func aReviewDrawsASecondCurveAndLeavesTheRestAlone() async throws {
        let model = await makeModel(ReviewServer())
        let (settings, meals, forecast) = (model.settings, model.meals, try #require(model.forecast))
        await model.askClaudeForReview()

        guard case let .shown(review, reviewed) = model.claudeReview else { Issue.record("\(model.claudeReview)"); return }
        #expect(review.mealChanges.map(\.to) == [.slow])
        #expect(model.forecast?.points.map(\.value) == forecast.points.map(\.value))
        #expect(reviewed.points.last?.value != forecast.points.last?.value)
        #expect(model.chartReviewedForecast(window: .fourHours) == reviewed.displayPoints)
        #expect(model.settings == settings && model.meals == meals)
        #expect(ClaudeReviewLog(file: directory.appending(path: "reviews.json")).entries.count == 1)

        model.saveMeal(meal(daysAgo: 0))
        guard case .failed = model.claudeReview else { Issue.record("still shown after a new Meal"); return }
        #expect(model.chartReviewedForecast(window: .fourHours).isEmpty)
    }

    @Test func theEvidenceIncludesReadingsThatArrivedSinceFoodsWereLearned() async throws {
        let server = ReviewServer()
        let model = await makeModel(server)
        let start = Date().addingTimeInterval(-3 * 86400 - 1800)
        history.append(readings: (-60...300).map { Reading(value: 7, timestamp: start.addingTimeInterval(Double($0) * 60), trend: .stable) })
        history.append(doses: [InsulinDose(kind: .bolus, units: 4.5, timestamp: start, insulinName: nil, deviceName: nil)])
        await model.askClaudeForReview()
        let context = try #require(server.asked.withLock { $0.first }).context
        #expect(context.contains("1 clean of"), "\(context)")
    }

    @Test(arguments: [200, 503]) func anAnswerAfterSigningOutIsDropped(status: Int) async throws {
        let holder = Mutex<GlucoseModel?>(nil)
        let server = ReviewServer(status: status) { await holder.withLock { $0 }?.signOut() }
        let model = await makeModel(server)
        holder.withLock { $0 = model }
        await model.askClaudeForReview()
        #expect(server.asked.withLock { $0.count } == 1)
        #expect(model.claudeReview == .none)
    }

    @Test func aFailureKeepsTheDefaultForecastAndSaysWhy() async throws {
        let model = await makeModel(ReviewServer(status: 503))
        await model.askClaudeForReview()
        #expect(model.claudeReview == .failed("Claude is busy."))
        #expect(model.forecast != nil)
    }
}
