import Crypto
import Foundation
import SugarbarCore

/// The Glooko entry one Sugarbar record should be, without the per-write stamps.
struct GlookoItem: Equatable {
    var fields: [String: JSONValue]
    /// When the meal was eaten or the dose taken.
    var eventAt: Date

    var fingerprint: String { GlookoItems.fingerprint(fields) }

    var isDeleted: Bool { fields["softDeleted"] == .bool(true) }

    func deleted() -> GlookoItem {
        var copy = self
        copy.fields["softDeleted"] = .bool(true)
        return copy
    }
}

enum GlookoItems {
    static let mealKind = "meal"
    static let manualDoseKind = "manualDose"
    static let penDoseKind = "penDose"

    static func collection(for sourceKind: String) -> String {
        sourceKind == mealKind ? "foods" : "insulins"
    }

    /// Derived from the Sugarbar id, so a retry after a crash writes the same Glooko entry again.
    static func guid(for sourceKind: String, id: String, purpose: String = "entry") -> String {
        var bytes = Array(SHA256.hash(data: Data("sugarbar/\(purpose)/\(sourceKind)/\(id)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
            String(hex[hex.index(hex.startIndex, offsetBy: range.lowerBound)..<hex.index(hex.startIndex, offsetBy: range.upperBound)])
        }
        return parts.joined(separator: "-")
    }

    static func fingerprint(_ fields: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(JSONValue.object(fields))) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// What goes on the wire: the item plus Glooko's required write stamps.
    static func wire(_ item: GlookoItem, now: Date) -> JSONValue {
        var fields = item.fields
        fields["updatedAt"] = .string(Timestamps.format(now))
        fields["syncTimestamp"] = .string(Timestamps.format(now))
        return .object(fields)
    }

    /// Nil when the record should not be in Glooko: deleted, planned, a scanned entry that is left out or that the user has yet to
    /// call priming or a Dose, or not a Dose Sugarbar sends.
    static func item(sourceKind: String, payload: JSONValue?, guid: String, mealGuid: String?, wallClock: GlookoWallClock) -> GlookoItem? {
        guard let payload else { return nil }
        switch sourceKind {
        case mealKind: return food(meal: payload, guid: guid, mealGuid: mealGuid, wallClock: wallClock)
        case manualDoseKind: return insulin(dose: payload, origin: "manual", guid: guid, wallClock: wallClock)
        case penDoseKind: return insulin(dose: payload, origin: "pen", guid: guid, wallClock: wallClock)
        default: return nil
        }
    }

    /// Swift's default `Date` coding: seconds since 2001-01-01, as the apps send it.
    struct MealPayload: Codable {
        var id: String
        var timestamp: Double
        var carbsGrams: Double
        var summary: String?
        var state: String?
        var carbAbsorption: String?
        var fatGrams: Double?
        var proteinGrams: Double?
        var energyKcal: Double?
    }

    struct DosePayload: Decodable {
        let kind: String
        let units: Double
        let timestamp: Double
        let insulinName: String?
        let origin: String?
        let pen: PenDoseInfo?
    }

    private static func food(meal payload: JSONValue, guid: String, mealGuid: String?, wallClock: GlookoWallClock) -> GlookoItem? {
        guard let meal = try? payload.decode(MealPayload.self), (meal.state ?? "eaten") == "eaten" else { return nil }
        let eatenAt = Date(timeIntervalSinceReferenceDate: meal.timestamp)
        let summary = (meal.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return GlookoItem(fields: [
            "guid": .string(guid),
            "mealGuid": .string(mealGuid ?? Self.guid(for: mealKind, id: meal.id, purpose: "meal")),
            "timestamp": .string(wallClock.format(eatenAt)),
            "name": .string(summary.isEmpty ? "Meal" : summary),
            "carbs": .double(meal.carbsGrams),
            "fat": meal.fatGrams.map(JSONValue.double) ?? .null,
            "protein": meal.proteinGrams.map(JSONValue.double) ?? .null,
            "calories": meal.energyKcal.map(JSONValue.double) ?? .null,
            "manuallyEnteredText": .bool(true),
            "numberOfServings": .int(0),
            "servingQuantity": .double(0),
            "servingUnit": .null,
            "source": .string("QuickAdd"),
            "softDeleted": .bool(false),
        ], eventAt: eatenAt)
    }

    /// A scanned pen Dose goes as a manual entry too: `deviceDelivered` entries hang on a pen Glooko itself has read.
    /// Glooko's read feed has more fields (`type`, `editable`, `incomplete`), but a write that sends them gets a 422.
    private static func insulin(dose payload: JSONValue, origin: String, guid: String, wallClock: GlookoWallClock) -> GlookoItem? {
        guard let dose = try? payload.decode(DosePayload.self), dose.origin == origin, dose.pen?.isLeftOut != true, dose.pen?.awaitsAnswer != true,
              dose.kind == "bolus" || dose.kind == "basal", dose.units > 0
        else { return nil }
        let takenAt = Date(timeIntervalSinceReferenceDate: dose.timestamp)
        let medication = medication(kind: dose.kind, name: dose.insulinName)
        return GlookoItem(fields: [
            "guid": .string(guid),
            "timestamp": .string(wallClock.format(takenAt)),
            "name": .string(medication.name),
            "value": .double(dose.units),
            "units": .string("units"),
            "insulinType": .string(dose.kind),
            "deviceDelivered": .bool(false),
            "manuallyEnteredText": .bool(medication.guid == nil),
            "meterGuid": .null,
            "cgmDeviceGuid": .null,
            "pumpGuid": .null,
            "insulinPenGuid": .null,
            "medicationGuid": medication.guid.map(JSONValue.string) ?? .null,
            "softDeleted": .bool(false),
        ], eventAt: takenAt)
    }

    /// A bolus goes as the Glooko app's own NovoRapid entry, as its pen doses read; Glooko's
    /// medication id for anything else is unknown, so other insulins (Tresiba, Fiasp) go by name,
    /// the way the owner's own Tresiba entries do.
    static func medication(kind: String, name: String?) -> (name: String, guid: String?) {
        let name = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = name.lowercased().replacingOccurrences(of: "®", with: "").replacingOccurrences(of: " ", with: "")
        if kind == "bolus", name.isEmpty || plain == "novorapid" {
            return ("Novorapid®", "NOVO_NOVORAPID")
        }
        if name.isEmpty { return (kind == "basal" ? "Tresiba" : "Insulin", nil) }
        return (name, nil)
    }

    /// The `meals` entry a Sugarbar food belongs to, written before the food as the Glooko app does.
    /// The endpoint refuses anything it does not know, `syncTimestamp` included.
    static func mealRecord(for food: GlookoItem, wallClock: GlookoWallClock, now: Date) -> JSONValue? {
        guard let guid = food.fields["mealGuid"]?.stringValue else { return nil }
        let hour = Calendar.current.dateComponents(in: wallClock.timeZone, from: food.eventAt).hour ?? 12
        let type = switch hour {
        case 4..<11: "breakfast"
        case 11..<15: "lunch"
        case 17..<21: "dinner"
        default: "snack"
        }
        return .object([
            "guid": .string(guid),
            "timestamp": food.fields["timestamp"] ?? .null,
            "name": .null,
            "type": .string(type),
            "image": .null,
            "favoriteGuid": .null,
            "contextTagGuids": .array([]),
            "externalId": .null,
            "softDeleted": .bool(food.isDeleted),
            "updatedAt": .string(Timestamps.format(now)),
        ])
    }

    /// A carbs entry made in the Glooko app, as a Sugarbar Meal with its own id.
    static func mealPayload(id: UUID, food: GlookoFood, wallClock: GlookoWallClock) -> JSONValue? {
        guard let carbs = food.carbs, carbs > 0, let timestamp = food.timestamp, let eatenAt = wallClock.parse(timestamp) else { return nil }
        return try? JSONValue(encoding: MealPayload(
            id: id.uuidString,
            timestamp: eatenAt.timeIntervalSinceReferenceDate,
            carbsGrams: carbs,
            summary: food.name ?? "",
            state: "eaten",
            carbAbsorption: "normal",
            fatGrams: food.fat,
            proteinGrams: food.protein,
            energyKcal: food.calories
        ))
    }

    /// Carbs, time and name as edited in the Glooko app, laid over the stored Meal. Only what differs
    /// from `sent`, the entry Glooko last had from Sugarbar, is taken, so everything Glooko does not
    /// hold (absorption, fat, protein, plan) and anything it merely hands back is kept as it was.
    static func merging(_ food: GlookoFood, into meal: JSONValue, sent: GlookoItem, wallClock: GlookoWallClock) -> JSONValue? {
        guard case .object(var fields) = meal, let carbs = food.carbs, carbs > 0,
              let timestamp = food.timestamp, let eatenAt = wallClock.parse(timestamp)
        else { return nil }
        if sent.fields["carbs"]?.doubleValue.map({ abs($0 - carbs) < 0.001 }) != true {
            fields["carbsGrams"] = .double(carbs)
        }
        if sent.fields["timestamp"]?.stringValue.flatMap(wallClock.parse).map({ abs($0.timeIntervalSince(eatenAt)) < 0.001 }) != true {
            fields["timestamp"] = .double(eatenAt.timeIntervalSinceReferenceDate)
        }
        if let name = food.name, sent.fields["name"]?.stringValue != name {
            fields["summary"] = .string(name)
        }
        return .object(fields)
    }

    /// What of a Glooko food Sugarbar reflects, to notice edits made in the Glooko app.
    static func remoteFingerprint(_ food: GlookoFood) -> String {
        remoteFingerprint(timestamp: food.timestamp, name: food.name, carbs: food.carbs, softDeleted: food.softDeleted ?? false)
    }

    /// The same for a food Sugarbar wrote, as the feed will hand it back.
    static func remoteFingerprint(_ item: GlookoItem) -> String {
        remoteFingerprint(
            timestamp: item.fields["timestamp"]?.stringValue, name: item.fields["name"]?.stringValue,
            carbs: item.fields["carbs"]?.doubleValue, softDeleted: item.isDeleted
        )
    }

    private static func remoteFingerprint(timestamp: String?, name: String?, carbs: Double?, softDeleted: Bool) -> String {
        fingerprint([
            "timestamp": timestamp.map(JSONValue.string) ?? .null,
            "name": name.map(JSONValue.string) ?? .null,
            "carbs": carbs.map(JSONValue.double) ?? .null,
            "softDeleted": .bool(softDeleted),
        ])
    }
}

extension JSONValue {
    init<T: Encodable>(encoding value: T) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }

    var doubleValue: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}
