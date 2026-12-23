import Foundation
import Logging
import PostgresNIO
import SugarbarCore

/// One account's synced data as the apps' own types, so the app code in SugarbarCore can run on it.
struct AccountData: Sendable {
    let db: PostgresClient
    let accountId: Int64
    let logger: Logger

    static let mealKind = "meal"
    static let manualDoseKind = "manualDose"
    static let penDoseKind = "penDose"
    static let foodKind = "food"
    static let contextNoteKind = "contextNote"

    func readings(in range: ClosedRange<Date>) async throws -> [SugarbarCore.Reading] {
        let from = Int64(range.lowerBound.timeIntervalSince1970.rounded(.down))
        let to = Int64(range.upperBound.timeIntervalSince1970.rounded(.up))
        let rows = try await db.query(
            "SELECT t, value, trend FROM readings WHERE account_id = \(accountId) AND t BETWEEN \(from) AND \(to) ORDER BY t",
            logger: logger
        )
        var readings: [SugarbarCore.Reading] = []
        for try await (t, value, trend) in rows.decode((Int64, Double, Int16).self) {
            readings.append(.init(value: value, timestamp: Date(timeIntervalSince1970: TimeInterval(t)), trend: Trend(apiValue: Int(trend))))
        }
        return readings
    }

    /// Doses from Glooko (pen and typed into the Glooko app), as the apps uploaded them.
    func glookoDoses(in range: ClosedRange<Date>) async throws -> [InsulinDose] {
        let from = Int64(range.lowerBound.timeIntervalSince1970.rounded(.down))
        let to = Int64(range.upperBound.timeIntervalSince1970.rounded(.up))
        let rows = try await db.query(
            "SELECT payload::text FROM doses WHERE account_id = \(accountId) AND NOT deleted AND t BETWEEN \(from) AND \(to)",
            logger: logger
        )
        var doses: [InsulinDose] = []
        for try await payload in rows.decode(String.self) {
            if let dose = try? JSONDecoder().decode(InsulinDose.self, from: Data(payload.utf8)), dose.isFromGlooko { doses.append(dose) }
        }
        return doses
    }

    func manualDoses(in range: ClosedRange<Date>) async throws -> [InsulinDose] {
        try await records(Self.manualDoseKind, in: range).compactMap { id, payload in
            guard let dose = try? payload.decode(InsulinDose.self), dose.isManual, dose.id == id else { return nil }
            return dose
        }
    }

    /// Every entry Sugarbar scanned from a pen, those left out included.
    func scannedDoses(in range: ClosedRange<Date>) async throws -> [InsulinDose] {
        try await records(Self.penDoseKind, in: range).compactMap { id, payload in
            guard let dose = try? payload.decode(InsulinDose.self), dose.isScanned, dose.id == id else { return nil }
            return dose
        }
    }

    func meals(in range: ClosedRange<Date>) async throws -> [Meal] {
        try await records(Self.mealKind, in: range).compactMap { id, payload in
            guard let meal = try? payload.decode(Meal.self), meal.id.uuidString == id else { return nil }
            return meal
        }
        .sorted { $0.timestamp < $1.timestamp }
    }

    func foods() async throws -> [Food] { try await personal(Self.foodKind) }

    func contextNotes() async throws -> [ContextNote] { try await personal(Self.contextNoteKind) }

    private func personal<Record: PersonalRecord>(_ kind: String) async throws -> [Record] {
        let rows = try await db.query(
            "SELECT id, payload::text FROM records WHERE account_id = \(accountId) AND kind = \(kind) AND NOT deleted",
            logger: logger
        )
        var result: [Record] = []
        for try await (id, payload) in rows.decode((String, String).self) {
            if let record = try? JSONDecoder().decode(Record.self, from: Data(payload.utf8)), record.id.uuidString == id { result.append(record) }
        }
        return result.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    /// How glucose went after each of `foods`, reading only the hours around the Meals with them.
    func foodLearning(_ foods: [Food], notes: [ContextNote], settings: Settings, glooko: GlookoView, now: Date, timeZone: TimeZone) async throws -> [UUID: FoodLearning] {
        guard !foods.isEmpty else { return [:] }
        let rules = FoodResponseRules.default
        let span = now.addingTimeInterval(-rules.lookback - 86400)...now
        let meals = try await meals(in: span)
        let wanted = Set(foods.map(\.id))
        var spans: [ClosedRange<Date>] = []
        for meal in meals where meal.foods?.contains(where: { wanted.contains($0.foodId) }) == true {
            let around = meal.timestamp.addingTimeInterval(-2 * 3600)...meal.timestamp.addingTimeInterval(rules.window + 3600)
            if let last = spans.last, last.upperBound >= around.lowerBound {
                spans[spans.count - 1] = last.lowerBound...max(last.upperBound, around.upperBound)
            } else {
                spans.append(around)
            }
        }
        let history = try await history(in: span, glooko: glooko, readings: spans)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return learnFoods(foods, in: FoodResponseData(history: history, meals: meals, notes: notes, settings: settings, now: now, calendar: calendar))
    }

    /// Live records of a kind whose payload `timestamp` (the apps' `Date` coding: seconds since 2001) is in range.
    private func records(_ kind: String, in range: ClosedRange<Date>) async throws -> [(String, JSONValue)] {
        let from = range.lowerBound.timeIntervalSinceReferenceDate
        let to = range.upperBound.timeIntervalSinceReferenceDate
        let rows = try await db.query(
            """
            SELECT id, payload::text FROM records
            WHERE account_id = \(accountId) AND kind = \(kind) AND NOT deleted
              AND (CASE WHEN jsonb_typeof(payload->'timestamp') = 'number' THEN (payload->>'timestamp')::float8 END) BETWEEN \(from) AND \(to)
            """,
            logger: logger
        )
        var result: [(String, JSONValue)] = []
        for try await (id, payload) in rows.decode((String, String).self) {
            if let value = try? JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)) { result.append((id, value)) }
        }
        return result
    }

    func record(kind: String, id: String) async throws -> (deleted: Bool, payload: JSONValue)? {
        let rows = try await db.query(
            "SELECT deleted, payload::text FROM records WHERE account_id = \(accountId) AND kind = \(kind) AND id = \(id)",
            logger: logger
        )
        for try await (deleted, payload) in rows.decode((Bool, String).self) {
            return (deleted, try JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)))
        }
        return nil
    }

    /// The settings the apps last synced, read section by section the way the apps apply them.
    func settings() async throws -> Settings {
        let rows = try await db.query(
            """
            SELECT kind, payload::text FROM records
            WHERE account_id = \(accountId) AND id = 'default' AND NOT deleted
              AND kind IN ('thresholds', 'therapy', 'dosing', 'alerts', 'therapyLearning', 'therapyProposal')
            """,
            logger: logger
        )
        var settings = Settings.default
        let decoder = JSONDecoder()
        for try await (kind, payload) in rows.decode((String, String).self) {
            let data = Data(payload.utf8)
            switch kind {
            case "thresholds":
                if let value = try? decoder.decode(Thresholds.self, from: data), value.isValid { settings.thresholds = value }
            case "therapy":
                if let value = try? decoder.decode(TherapySettings.self, from: data), value.isValid { settings.therapy = value }
            case "dosing":
                if let value = try? decoder.decode(DosingSettings.self, from: data) { settings.dosing = value }
            case "alerts":
                if let value = try? decoder.decode(AlertSettings.self, from: data) { settings.alerts = value }
            case "therapyLearning":
                if let value = try? decoder.decode(TherapyLearning.self, from: data) { settings.therapyLearning = value }
            case TherapyProposalRecord.kind:
                if let value = try? decoder.decode(TherapyProposalRecord.self, from: data) { settings.therapyProposal = value.proposal }
            default: break
            }
        }
        return settings
    }

    /// The Glooko bridge's per-item status (`meal/<id>`, `manualDose/<id>`, `penDose/<id>`) and the time zone the apps set.
    func glooko() async throws -> GlookoView {
        let rows = try await db.query(
            """
            SELECT kind, id, payload::text FROM records
            WHERE account_id = \(accountId) AND NOT deleted
              AND (kind = 'glookoStatus' OR (kind = 'glookoSettings' AND id = 'default'))
            """,
            logger: logger
        )
        var view = GlookoView()
        let decoder = JSONDecoder()
        for try await (kind, id, payload) in rows.decode((String, String, String).self) {
            let data = Data(payload.utf8)
            if kind == "glookoSettings" {
                view.settings = try? decoder.decode(GlookoBridgeSettings.self, from: data)
            } else if let status = try? decoder.decode(GlookoItemStatus.self, from: data) {
                view.items[id] = status
            }
        }
        return view
    }

    /// History as the apps hold it: Readings, scanned, Glooko and manual Doses, with the bridge's echoes so
    /// `doses(in:)` reconciles exactly as the apps do.
    /// With `spans`, only the Readings in those.
    func history(in range: ClosedRange<Date>, glooko: GlookoView, readings spans: [ClosedRange<Date>]? = nil) async throws -> InMemoryHistoryStore {
        let history = InMemoryHistoryStore()
        let widened = range.lowerBound.addingTimeInterval(-doseReconciliationMargin)...range.upperBound.addingTimeInterval(doseReconciliationMargin)
        for span in spans ?? [range] { history.append(readings: try await readings(in: span)) }
        history.append(doses: try await glookoDoses(in: widened))
        history.append(doses: try await manualDoses(in: widened))
        history.append(doses: try await scannedDoses(in: widened))
        history.updateGlookoZones { $0.bridge = glooko.settings?.timeZone }
        history.setGlookoEchoes(glooko.echoes)
        return history
    }
}

struct GlookoView: Sendable {
    var settings: GlookoBridgeSettings?
    var items: [String: GlookoItemStatus] = [:]

    var echoes: Set<GlookoEcho> { Set(items.values.flatMap { $0.echoes ?? [] }) }

    func state(of meal: Meal) -> GlookoItemState? { items["meal/\(meal.id.uuidString)"]?.state }
    func state(of dose: InsulinDose) -> GlookoItemState? { items["\(dose.isScanned ? "penDose" : "manualDose")/\(dose.id)"]?.state }
}
