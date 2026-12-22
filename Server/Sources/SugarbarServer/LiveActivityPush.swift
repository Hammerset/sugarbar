import Foundation
import SugarbarCore

/// One ActivityKit push. iOS decodes `content-state` with the default JSON strategies, so nothing here may use others.
struct LiveActivityPush: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case start(startedAt: Date)
        case update
        /// Takes it off the Lock Screen at once.
        case end
    }

    /// ActivityKit's limit for the whole payload.
    static let maximumBytes = 4096

    var event: Event
    var state: LockScreenState
    var staleDate: Date?
    var sentAt: Date
    var expires: Date
    /// Priority 10, which counts toward iOS's push budget; the others go out as priority 5, which iOS may hold back.
    var isUrgent: Bool

    func payload() throws -> Data {
        var aps = Aps(event: "update", timestamp: Self.seconds(sentAt), state: state, staleDate: staleDate.map(Self.seconds))
        switch event {
        case .update: break
        case .end:
            aps.event = "end"
            aps.dismissalDate = Self.seconds(sentAt) - 1
        case .start(let startedAt):
            aps.event = "start"
            aps.attributesType = liveActivityAttributesType
            aps.attributes = ["startedAt": Self.seconds(startedAt)]
            aps.inputPushToken = 1
            // iOS requires an alert here. Without a sound, and without a number that could be old when it is read.
            aps.alert = ["title": "Glucose on the Lock Screen", "body": "Started again, since iOS ends it after 8 hours."]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(["aps": aps])
    }

    private static func seconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }

    private struct Aps: Encodable {
        var event: String
        var timestamp: Int
        var state: LockScreenState
        var staleDate: Int?
        var dismissalDate: Int?
        var attributesType: String?
        var attributes: [String: Int]?
        var inputPushToken: Int?
        var alert: [String: String]?

        enum CodingKeys: String, CodingKey {
            case event, timestamp, attributes, alert
            case state = "content-state"
            case staleDate = "stale-date"
            case dismissalDate = "dismissal-date"
            case attributesType = "attributes-type"
            case inputPushToken = "input-push-token"
        }
    }
}

/// One iPhone's Live Activity as the server knows it.
struct LiveActivityRow: Equatable, Sendable {
    var deviceId: String
    var environment: PushDevice.Environment
    var frequentUpdates = true
    var startToken: String?
    var mayStart = true
    var updateToken: String?
    var startedAt: Date?
    /// A start went out and the iPhone has not answered with the new one's token yet.
    var startSentAt: Date?
    var sentFingerprint: String?
    /// The state of the number last sent (its Band, or why there is none).
    var sentLook: String?
    var urgentAt: Date?
}

/// What one run does for one iPhone.
struct LiveActivityPlan: Equatable, Sendable {
    enum Send: Equatable, Sendable { case update(urgent: Bool), end }

    /// A Reading turns Stale after 5 minutes, and priority 5 may be held back longer than that, so every third minute goes out urgent.
    static let urgentInterval: TimeInterval = 170
    static let urgentIntervalWithoutFrequentUpdates: TimeInterval = 15 * 60

    var starts = false
    var send: Send?

    init(row: LiveActivityRow, state: LockScreenState, fingerprint: String, now: Date) {
        let look = Self.look(state, now: now)
        let age = row.startedAt.map { now.timeIntervalSince($0) } ?? 0
        let isDue = row.updateToken == nil || age >= LiveActivityLifetime.renewAfter
        // One start at a time: if the app is force-quit the new one's token never comes, and each further start would
        // add another banner and another Live Activity nobody can update.
        starts = isDue && row.mayStart && row.startToken != nil && row.startSentAt == nil && Self.isWorthStarting(state, now: now)
        guard row.updateToken != nil else { return }
        if age >= LiveActivityLifetime.endAfter {
            send = .end
        } else if fingerprint != row.sentFingerprint {
            let interval = row.frequentUpdates ? Self.urgentInterval : Self.urgentIntervalWithoutFrequentUpdates
            send = .update(urgent: look != row.sentLook || row.urgentAt.map { now.timeIntervalSince($0) >= interval } ?? true)
        }
    }

    static func look(_ state: LockScreenState, now: Date) -> String {
        switch state.glance(at: now).content {
        case .empty: "empty"
        case .warmingUp: "warmingUp"
        case .stale: "stale"
        case let .live(_, band, _, _): "\(band)"
        }
    }

    /// Not with old or no data: it would announce itself with a banner and have nothing to show.
    private static func isWorthStarting(_ state: LockScreenState, now: Date) -> Bool {
        switch state.glance(at: now).content {
        case .live, .warmingUp: true
        case .stale, .empty: false
        }
    }
}
