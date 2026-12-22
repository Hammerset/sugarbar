import Foundation

public struct Settings: Equatable, Sendable {
    public var thresholds: Thresholds
    public var pollCadence: TimeInterval
    public var selectedPatientId: String?
    public var disclaimerAcknowledged: Bool
    public var alerts: AlertSettings
    public var therapy: TherapySettings
    public var therapyLearning: TherapyLearning
    public var dosing: DosingSettings
    /// The latest Therapy Proposal, kept after it is approved or rejected so every device sees the decision.
    public var therapyProposal: TherapyProposal?
    public var foodForecast: FoodForecastSettings

    public init(
        thresholds: Thresholds,
        pollCadence: TimeInterval,
        selectedPatientId: String?,
        disclaimerAcknowledged: Bool,
        alerts: AlertSettings = .default,
        therapy: TherapySettings = .default,
        therapyLearning: TherapyLearning = .default,
        dosing: DosingSettings = .default,
        therapyProposal: TherapyProposal? = nil,
        foodForecast: FoodForecastSettings = .default
    ) {
        self.thresholds = thresholds
        self.pollCadence = pollCadence
        self.selectedPatientId = selectedPatientId
        self.disclaimerAcknowledged = disclaimerAcknowledged
        self.alerts = alerts
        self.therapy = therapy
        self.therapyLearning = therapyLearning
        self.dosing = dosing
        self.therapyProposal = therapyProposal
        self.foodForecast = foodForecast
    }

    public static let cadenceRange: ClosedRange<TimeInterval> = 30...300

    public static let `default` = Settings(
        thresholds: .standard,
        pollCadence: 60,
        selectedPatientId: nil,
        disclaimerAcknowledged: false
    )
}

public enum SettingsSection: Sendable {
    case thresholds, therapy, dosing, alerts, therapyLearning, therapyProposal, foodForecast
}

public protocol SettingsStore: Sendable {
    func load() -> Settings
    func save(_ settings: Settings)
    /// False when the section reads as defaults only because nothing readable is stored for it.
    func hasStored(_ section: SettingsSection) -> Bool
    /// A token Sync leaves beside the settings: finding it gone later means the store was wiped or replaced.
    func syncMarker() -> String?
    func setSyncMarker(_ marker: String)
}

public extension SettingsStore {
    func hasStored(_ section: SettingsSection) -> Bool { true }
}

/// UserDefaults-backed store. Reads are defensive: a missing key falls back to the
/// default, out-of-order custom thresholds collapse to `.standard`, and an out-of-range
/// cadence is clamped — so a tampered or partially-written domain can never poison the app.
public final class UserDefaultsSettingsStore: SettingsStore, @unchecked Sendable {
    private enum Key {
        static let urgentLow = "thresholds.urgentLow"
        static let low = "thresholds.low"
        static let high = "thresholds.high"
        static let urgentHigh = "thresholds.urgentHigh"
        static let pollCadence = "poll.cadence"
        static let selectedPatientId = "connection.patientId"
        static let disclaimerAcknowledged = "disclaimer.acknowledged"
        static let alerts = "alerts.settings"
        static let therapyLearning = "therapy.learning"
        static let dosing = "dosing.settings"
        static let therapyProposal = "therapy.proposal"
        static let foodForecast = "food.forecast"
        static let syncMarker = "sync.settingsMarker"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .sugarbarShared) {
        self.defaults = defaults
    }

    public func load() -> Settings {
        Settings(
            thresholds: loadThresholds(),
            pollCadence: loadCadence(),
            selectedPatientId: defaults.string(forKey: Key.selectedPatientId),
            disclaimerAcknowledged: defaults.bool(forKey: Key.disclaimerAcknowledged),
            alerts: loadAlerts(),
            therapy: TherapySettings.load(from: defaults),
            therapyLearning: loadTherapyLearning(),
            dosing: loadDosing(),
            therapyProposal: defaults.data(forKey: Key.therapyProposal).flatMap { try? JSONDecoder().decode(TherapyProposal.self, from: $0) },
            foodForecast: defaults.data(forKey: Key.foodForecast).flatMap { try? JSONDecoder().decode(FoodForecastSettings.self, from: $0) } ?? .default
        )
    }

    public func save(_ settings: Settings) {
        defaults.set(settings.thresholds.urgentLow, forKey: Key.urgentLow)
        defaults.set(settings.thresholds.low, forKey: Key.low)
        defaults.set(settings.thresholds.high, forKey: Key.high)
        defaults.set(settings.thresholds.urgentHigh, forKey: Key.urgentHigh)
        defaults.set(settings.pollCadence, forKey: Key.pollCadence)
        defaults.set(settings.disclaimerAcknowledged, forKey: Key.disclaimerAcknowledged)
        if let alerts = try? JSONEncoder().encode(settings.alerts) {
            defaults.set(alerts, forKey: Key.alerts)
        }
        if let patientId = settings.selectedPatientId {
            defaults.set(patientId, forKey: Key.selectedPatientId)
        } else {
            defaults.removeObject(forKey: Key.selectedPatientId)
        }
        settings.therapy.save(to: defaults)
        if let dosing = try? JSONEncoder().encode(settings.dosing) {
            defaults.set(dosing, forKey: Key.dosing)
        }
        if let learning = try? JSONEncoder().encode(settings.therapyLearning) {
            defaults.set(learning, forKey: Key.therapyLearning)
        }
        if let food = try? JSONEncoder().encode(settings.foodForecast) {
            defaults.set(food, forKey: Key.foodForecast)
        }
        if let proposal = settings.therapyProposal {
            if let data = try? JSONEncoder().encode(proposal) { defaults.set(data, forKey: Key.therapyProposal) }
        } else {
            defaults.removeObject(forKey: Key.therapyProposal)
        }
    }

    public func syncMarker() -> String? { defaults.string(forKey: Key.syncMarker) }

    public func setSyncMarker(_ marker: String) { defaults.set(marker, forKey: Key.syncMarker) }

    public func hasStored(_ section: SettingsSection) -> Bool {
        func decodes<T: Decodable>(_ type: T.Type, _ key: String) -> Bool {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) } != nil
        }
        switch section {
        case .thresholds:
            return defaults.object(forKey: Key.urgentLow) != nil && Thresholds.validated(
                urgentLow: defaults.double(forKey: Key.urgentLow),
                low: defaults.double(forKey: Key.low),
                high: defaults.double(forKey: Key.high),
                urgentHigh: defaults.double(forKey: Key.urgentHigh)
            ) != nil
        case .therapy: return defaults.object(forKey: "therapy.insulinDuration") != nil
        case .dosing: return decodes(DosingSettings.self, Key.dosing)
        case .alerts: return decodes(AlertSettings.self, Key.alerts)
        case .therapyLearning: return decodes(TherapyLearning.self, Key.therapyLearning)
        case .therapyProposal: return decodes(TherapyProposal.self, Key.therapyProposal)
        case .foodForecast: return decodes(FoodForecastSettings.self, Key.foodForecast)
        }
    }

    private func loadTherapyLearning() -> TherapyLearning {
        guard let data = defaults.data(forKey: Key.therapyLearning) else { return .default }
        return (try? JSONDecoder().decode(TherapyLearning.self, from: data)) ?? .default
    }

    private func loadThresholds() -> Thresholds {
        guard defaults.object(forKey: Key.urgentLow) != nil else { return .standard }
        return Thresholds.validated(
            urgentLow: defaults.double(forKey: Key.urgentLow),
            low: defaults.double(forKey: Key.low),
            high: defaults.double(forKey: Key.high),
            urgentHigh: defaults.double(forKey: Key.urgentHigh)
        ) ?? .standard
    }

    private func loadAlerts() -> AlertSettings {
        guard let data = defaults.data(forKey: Key.alerts) else { return .default }
        return (try? JSONDecoder().decode(AlertSettings.self, from: data)) ?? .default
    }

    private func loadDosing() -> DosingSettings {
        guard let data = defaults.data(forKey: Key.dosing) else { return .default }
        return (try? JSONDecoder().decode(DosingSettings.self, from: data)) ?? .default
    }

    private func loadCadence() -> TimeInterval {
        guard defaults.object(forKey: Key.pollCadence) != nil else { return Settings.default.pollCadence }
        let stored = defaults.double(forKey: Key.pollCadence)
        return min(max(stored, Settings.cadenceRange.lowerBound), Settings.cadenceRange.upperBound)
    }
}

public final class InMemorySettingsStore: SettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var settings: Settings
    private var marker: String?

    public init(_ settings: Settings = .default) {
        self.settings = settings
    }

    public func syncMarker() -> String? { lock.withLock { marker } }

    public func setSyncMarker(_ marker: String) { lock.withLock { self.marker = marker } }

    public func load() -> Settings {
        lock.withLock { settings }
    }

    public func save(_ settings: Settings) {
        lock.withLock { self.settings = settings }
    }
}
