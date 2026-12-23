#if canImport(CryptoKit)
import Foundation

/// A settings section changed both here and on the Sync Server, neither knowing of the other. The values
/// on this device stay in use here, and the server's on the server, until the user picks.
public struct SettingsConflict: Codable, Equatable, Sendable, Identifiable {
    public let kind: SyncKind
    let updatedAt: SyncStamp
    let payload: JSONValue

    public var id: SyncKind { kind }
    public var name: String { kind.settingsName }
    /// When the server's version was made.
    public var serverDate: Date { updatedAt.date }

    /// What differs between `settings` and the server's version; nil when this app version cannot read that one.
    public func differences(from settings: Settings) -> [SettingsDifference]? {
        guard let server = settings.replacing(kind, with: payload) else { return nil }
        return settingsDifferences(kind, device: settings, server: server)
    }
}

public struct SettingsDifference: Equatable, Sendable, Identifiable {
    public let name: String
    public let device: String
    public let server: String

    public var id: String { name }
}

public enum SettingsChoice: Sendable {
    case thisDevice, server
}

extension SyncKind {
    public var settingsName: String {
        switch self {
        case .therapy: "Therapy Settings"
        case .dosing: "Dose Settings"
        case .thresholds: "Reference Range"
        case .alerts: "Alerts"
        case .therapyLearning: "Therapy Changes"
        case .therapyProposal: "Therapy Proposal"
        case .meal, .manualDose, .penDose, .pen, .food, .contextNote: rawValue
        }
    }
}

func settingsDifferences(_ kind: SyncKind, device: Settings, server: Settings) -> [SettingsDifference] {
    func number(_ value: Double, _ unit: String) -> String { "\(formatTherapyNumber(value)) \(unit)" }
    let rows: [(String, String, String)]
    switch kind {
    case .therapy:
        rows = TherapyQuantity.allCases.map { quantity in
            func text(_ therapy: TherapySettings) -> String { therapy[quantity].map(quantity.format) ?? "not set" }
            return (quantity.name, text(device.therapy), text(server.therapy))
        }
    case .dosing:
        let (a, b) = (device.dosing, server.dosing)
        rows = [
            ("Target glucose", number(a.targetGlucose, "mmol/L"), number(b.targetGlucose, "mmol/L")),
            ("Pen dose step", number(a.penStep, "u"), number(b.penStep, "u")),
            ("Maximum single dose", number(a.maxSingleDose, "u"), number(b.maxSingleDose, "u")),
            ("Warn above insulin on board", number(a.stackingInsulinOnBoard, "u"), number(b.stackingInsulinOnBoard, "u")),
            ("Warn within", number(a.stackingInterval / 3600, "h"), number(b.stackingInterval / 3600, "h")),
        ]
    case .thresholds:
        let (a, b) = (device.thresholds, server.thresholds)
        rows = [
            ("Urgent low", number(a.urgentLow, "mmol/L"), number(b.urgentLow, "mmol/L")),
            ("Low", number(a.low, "mmol/L"), number(b.low, "mmol/L")),
            ("High", number(a.high, "mmol/L"), number(b.high, "mmol/L")),
            ("Urgent high", number(a.urgentHigh, "mmol/L"), number(b.urgentHigh, "mmol/L")),
        ]
    default: rows = []
    }
    return rows.filter { $0.1 != $0.2 }.map { SettingsDifference(name: $0.0, device: $0.1, server: $0.2) }
}

// MARK: Reading and merging sections

extension Settings {
    /// These settings with one section from the server; nil when that section cannot be read whole, since
    /// the parts that cannot would otherwise turn into defaults.
    func replacing(_ kind: SyncKind, with payload: JSONValue) -> Settings? {
        guard case let .object(fields) = payload else { return nil }
        var updated = self
        do {
            switch kind {
            case .thresholds:
                updated.thresholds = try payload.decode(Thresholds.self)
                guard updated.thresholds.isValid else { return nil }
            case .therapy:
                updated.therapy = try payload.decode(TherapySettings.self)
                guard updated.therapy.isValid else { return nil }
            case .dosing:
                let dosing = try payload.decode(DosingSettings.self)
                guard fields["targetGlucose"] == .number(dosing.targetGlucose), fields["penStep"] == .number(dosing.penStep),
                      fields["maxSingleDose"] == .number(dosing.maxSingleDose) else { return nil }
                updated.dosing = dosing
            case .alerts:
                let alerts = try payload.decode(AlertSettings.self)
                guard fields["isEnabled"] == .bool(alerts.isEnabled), fields["enabledLevels"] != nil else { return nil }
                updated.alerts = alerts
            case .therapyLearning: updated.therapyLearning = try payload.decode(TherapyLearning.self)
            case .therapyProposal: updated.therapyProposal = try payload.decode(TherapyProposalRecord.self).proposal
            case .meal, .manualDose, .penDose, .pen, .food, .contextNote: return nil
            }
        } catch {
            return nil
        }
        return updated
    }
}

enum SettingsMerge: Equatable {
    case use(JSONValue)
    case ask
}

/// How to bring together a section changed here and on the server since `base`, the version both started
/// from (nil when this device never synced it). Values that decide a dose or a warning level are the user's call.
func mergeSettings(_ kind: SyncKind, base: JSONValue?, local: JSONValue, remote: JSONValue) -> SettingsMerge {
    switch kind {
    case .therapy, .dosing, .thresholds: return .ask
    case .alerts:
        // One switch at a time: a Snooze set here must not undo an alert turned on elsewhere.
        guard case let .object(old)? = base, case let .object(mine) = local, case let .object(theirs) = remote else { return .use(remote) }
        return .use(.object(threeWay(old, mine, theirs) { $0?.canonicalText == $1?.canonicalText }))
    case .therapyLearning:
        guard let mine = try? local.decode(TherapyLearning.self), let theirs = try? remote.decode(TherapyLearning.self) else { return .ask }
        let merged = mine.merged(into: theirs, since: base.flatMap { try? $0.decode(TherapyLearning.self) })
        return (try? JSONValue(encoding: merged)).map(SettingsMerge.use) ?? .ask
    case .therapyProposal:
        // The user's answer to a proposal holds, unless the server has another proposal by now.
        guard let mine = (try? local.decode(TherapyProposalRecord.self))?.proposal,
              let theirs = (try? remote.decode(TherapyProposalRecord.self))?.proposal,
              mine.id == theirs.id, theirs.status == .pending
        else { return .use(remote) }
        return .use(local)
    case .meal, .manualDose, .penDose, .pen, .food, .contextNote: return .use(remote)
    }
}

/// What changed here since `base`, on top of `theirs`.
func threeWay<Key: Hashable, Value: Equatable>(
    _ base: [Key: Value], _ mine: [Key: Value], _ theirs: [Key: Value], same: (Value?, Value?) -> Bool = { $0 == $1 }
) -> [Key: Value] {
    var result = theirs
    for key in Set(base.keys).union(mine.keys) where !same(mine[key], base[key]) { result[key] = mine[key] }
    return result
}

extension TherapyLearning {
    /// Every entry of both Change Logs and every Therapy Version of both, and the rest as changed here
    /// since `base`; with no `base` the server's value stands and this device only adds to it.
    func merged(into server: TherapyLearning, since base: TherapyLearning?) -> TherapyLearning {
        func combined<Item: Identifiable>(_ theirs: [Item], _ mine: [Item], _ date: (Item) -> Date) -> [Item] {
            let known = Set(theirs.map(\.id))
            let added = mine.filter { !known.contains($0.id) }
            return added.isEmpty ? theirs : (theirs + added).sorted { date($0) < date($1) }
        }
        func days(_ learning: TherapyLearning) -> [String: ExcludedDay.Reason] {
            Dictionary(learning.excludedDays.map { ($0.day, $0.reason) }) { $1 }
        }
        var result = server
        result.changes = Array(combined(server.changes, changes, \.date).suffix(Self.maximumChanges))
        // Each device may have made its own baseline; one is enough.
        let mine = server.versions.contains(where: \.isBaseline) ? versions.filter { !$0.isBaseline } : versions
        result.versions = Array(combined(server.versions, mine, \.date).suffix(Self.maximumVersions))
        if let base {
            result.dismissed = threeWay(base.dismissed, dismissed, server.dismissed)
            result.excludedDays = threeWay(days(base), days(self), days(server))
                .map { ExcludedDay(day: $0.key, reason: $0.value) }.sorted { $0.day < $1.day }
            if rejectedProposal != base.rejectedProposal { result.rejectedProposal = rejectedProposal }
        } else {
            result.dismissed.merge(dismissed) { theirs, _ in theirs }
            result.excludedDays = days(server).merging(days(self)) { theirs, _ in theirs }
                .map { ExcludedDay(day: $0.key, reason: $0.value) }.sorted { $0.day < $1.day }
        }
        return result
    }
}
#endif
