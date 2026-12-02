import Foundation

/// What the Sync Server reports about the Alerts it pushes, through a synced `serverAlerts/status` record.
/// `devices` holds a short hash of each registered push token (see `pushDeviceReference`).
public struct ServerAlertStatus: Codable, Equatable, Sendable {
    public static let kind = "serverAlerts"
    /// The app takes alerting back when the server has not said it is fine for this long.
    public static let maximumAge: TimeInterval = 20 * 60

    public var state: String
    public var message: String?
    public var checkedAt: String?
    public var devices: [String]

    public init(state: String, message: String? = nil, checkedAt: Date?, devices: [String]) {
        self.state = state
        self.message = message
        self.checkedAt = checkedAt.map { Self.formatter.string(from: $0) }
        self.devices = devices
    }

    public var isPushing: Bool { state == "ok" }

    public var checkedDate: Date? { checkedAt.flatMap(Self.formatter.date(from:)) }

    private nonisolated(unsafe) static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

/// Whether this device leaves Alerts to the server's pushes: only while the server recently said it reaches this device.
public func serverOwnsAlerts(_ status: ServerAlertStatus?, deviceReference: String?, now: Date) -> Bool {
    guard let status, status.isPushing, let deviceReference, status.devices.contains(deviceReference),
          let checked = status.checkedDate else { return false }
    return now.timeIntervalSince(checked) < ServerAlertStatus.maximumAge
}

/// The more recently checked of two copies of the status, one synced and one fetched directly.
public func newestServerAlertStatus(_ a: ServerAlertStatus?, _ b: ServerAlertStatus?) -> ServerAlertStatus? {
    guard let a else { return b }
    guard let b else { return a }
    return (b.checkedDate ?? .distantPast) > (a.checkedDate ?? .distantPast) ? b : a
}
