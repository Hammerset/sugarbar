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

/// Whether this device leaves Alerts to the server's pushes. In the background the app cannot
/// sync, so the last word from the server stands; while open, it must be recent, or the app alerts itself.
public func serverOwnsAlerts(_ status: ServerAlertStatus?, deviceReference: String?, isInForeground: Bool, now: Date) -> Bool {
    guard let status, status.isPushing, let deviceReference, status.devices.contains(deviceReference) else { return false }
    guard isInForeground else { return true }
    guard let checked = status.checkedDate else { return false }
    return now.timeIntervalSince(checked) < ServerAlertStatus.maximumAge
}
