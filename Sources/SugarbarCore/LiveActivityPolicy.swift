import Foundation

/// iOS ends a Live Activity after 8 hours and leaves the ended one, with its last content, on the Lock Screen for up
/// to 4 more. The server renews before that, and takes the old one down in time if no renewal came through.
public enum LiveActivityLifetime {
    public static let maximum: TimeInterval = 8 * 3600
    public static let renewAfter: TimeInterval = 7.5 * 3600
    public static let endAfter: TimeInterval = 7 * 3600 + 55 * 60
    /// iOS marks a Live Activity stale no sooner than 2 minutes after its last update, whatever its stale date says
    /// (seen in the iOS 27.3 Simulator), and nothing else redraws it.
    public static let shortestStaleDelay: TimeInterval = 120
    /// Opening the app restarts one this old: silent, unlike the server's renewal, which iOS makes announce itself.
    public static let refreshInAppAfter: TimeInterval = 2 * 3600
}

public let liveActivityAttributesType = "GlucoseActivityAttributes"

/// What an iPhone tells the server about its Live Activity, whole each time, so a lost request is made up by the next.
public struct LiveActivityRegistration: Codable, Equatable, Sendable {
    public struct Running: Codable, Equatable, Sendable {
        public var id: String
        /// Changes during the Live Activity's life.
        public var token: String
        public var startedAt: Int

        public init(id: String, token: String, startedAt: Int) {
            self.id = id
            self.token = token
            self.startedAt = startedAt
        }
    }

    /// Made up by the install, since the push tokens change.
    public var deviceId: String
    public var environment: String
    /// iOS's Frequent Updates switch for the app; without it the server keeps to a smaller push budget.
    public var frequentUpdates: Bool
    public var startToken: String?
    public var running: Running?
    /// Whether the server may start one: no after the user swiped it away, until the app is opened again.
    public var mayStart: Bool

    public init(deviceId: String, environment: String, frequentUpdates: Bool, startToken: String?, running: Running?, mayStart: Bool) {
        self.deviceId = deviceId
        self.environment = environment
        self.frequentUpdates = frequentUpdates
        self.startToken = startToken
        self.running = running
        self.mayStart = mayStart
    }
}

public struct LiveActivityReply: Codable, Equatable, Sendable {
    /// The server polls glucose for this account and has an APNs key.
    public var pushes: Bool
    /// Why the last push to this iPhone failed.
    public var lastError: String?

    public init(pushes: Bool, lastError: String? = nil) {
        self.pushes = pushes
        self.lastError = lastError
    }
}

/// What the app does with its Live Activity when it has something new to show.
public enum LiveActivityStep: Equatable, Sendable {
    case none, start, update, restart
}

/// Only an app in the foreground may start one. One the user swiped away stays away until then.
public func liveActivityStep(isOn: Bool, inForeground: Bool, runningSince: Date?, now: Date) -> LiveActivityStep {
    guard isOn else { return .none }
    guard let runningSince else { return inForeground ? .start : .none }
    let age = now.timeIntervalSince(runningSince)
    return inForeground && age >= LiveActivityLifetime.refreshInAppAfter ? .restart : .update
}
