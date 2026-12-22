@preconcurrency import ActivityKit
import Foundation
import Observation
import SugarbarCore
import SugarbarUI
import UIKit

/// Runs the Live Activity on this iPhone and keeps the Sync Server told how to push to it. The app starts and updates
/// it while it is open; the rest of the time the server does, also starting the next one before iOS ends this one.
@MainActor
@Observable
final class LiveActivityController {
    typealias GlucoseActivity = Activity<GlucoseActivityAttributes>

    static let shared = LiveActivityController()

    private enum Key {
        static let isOn = "liveActivity.isOn"
        static let deviceId = "liveActivity.deviceId"
        static let wasDismissed = "liveActivity.wasDismissed"
        static let isOnServer = "liveActivity.isOnServer"
    }

    private(set) var isOn: Bool
    private(set) var isAllowed: Bool
    private(set) var allowsFrequentUpdates: Bool
    private(set) var reply: LiveActivityReply?
    private(set) var serverProblem: String?
    private(set) var startProblem: String?

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let authorization = ActivityAuthorizationInfo()
    /// Starts as the last one saved: iOS can launch the app in the background to hand over a token, before anything is
    /// polled, and the server must not take that for being signed out. Signing out clears the saved one.
    @ObservationIgnored private var state = LockScreenStateStore().load()
    @ObservationIgnored private var observed: Set<String> = []
    /// Ones this app ended itself, so their end is not taken for the user swiping them away.
    @ObservationIgnored private var ended: Set<String> = []
    @ObservationIgnored private var registered: (LiveActivityRegistration, SyncConfiguration, Date)?
    @ObservationIgnored private var isRegistering = false

    private init() {
        isOn = defaults.bool(forKey: Key.isOn)
        isAllowed = authorization.areActivitiesEnabled
        allowsFrequentUpdates = authorization.frequentPushesEnabled
    }

    private var deviceId: String {
        if let id = defaults.string(forKey: Key.deviceId) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Key.deviceId)
        return id
    }

    /// Set when the user swipes the Live Activity away: it stays away until the app is opened again.
    private var wasDismissed: Bool {
        get { defaults.bool(forKey: Key.wasDismissed) }
        set { defaults.set(newValue, forKey: Key.wasDismissed) }
    }

    private var running: [GlucoseActivity] {
        GlucoseActivity.activities
            .filter { ($0.activityState == .active || $0.activityState == .stale) && !ended.contains($0.id) }
            .sorted { $0.attributes.startedAt < $1.attributes.startedAt }
    }

    /// At launch, also one iOS makes in the background: that is when it hands over the tokens of a Live Activity the server started.
    func observe() {
        Task {
            for await _ in GlucoseActivity.pushToStartTokenUpdates { await register() }
        }
        Task {
            for await activity in GlucoseActivity.activityUpdates { follow(activity) }
        }
        Task {
            for await isAllowed in authorization.activityEnablementUpdates {
                self.isAllowed = isAllowed
                await register()
            }
        }
        Task {
            for await isEnabled in authorization.frequentPushEnablementUpdates {
                allowsFrequentUpdates = isEnabled
                await register()
            }
        }
        for activity in GlucoseActivity.activities { follow(activity) }
    }

    private func follow(_ activity: GlucoseActivity) {
        guard isOn else {
            end(activity)
            return
        }
        guard observed.insert(activity.id).inserted else { return }
        Task {
            for await _ in activity.pushTokenUpdates {
                // The one before stays up until its successor can be updated, so there is always one the server reaches.
                endReplaced()
                await register()
            }
        }
        Task {
            for await state in activity.activityStateUpdates {
                switch state {
                case .dismissed:
                    let age = Date().timeIntervalSince1970 - Double(activity.attributes.startedAt)
                    // That late it is the server or iOS that removed it.
                    if !ended.contains(activity.id), running.isEmpty, age < LiveActivityLifetime.endAfter { wasDismissed = true }
                    await register()
                case .ended:
                    // iOS would leave the last value on the Lock Screen for hours.
                    end(activity)
                    await register()
                default: break
                }
            }
        }
    }

    private func end(_ activity: GlucoseActivity) {
        ended.insert(activity.id)
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    private func endReplaced() {
        guard let newest = running.last(where: { $0.pushToken != nil }) else { return }
        for activity in running where activity.attributes.startedAt < newest.attributes.startedAt { end(activity) }
    }

    func setOn(_ isOn: Bool) {
        self.isOn = isOn
        defaults.set(isOn, forKey: Key.isOn)
        startProblem = nil
        serverProblem = nil
        if isOn {
            wasDismissed = false
            show(state, opened: false)
        } else {
            for activity in GlucoseActivity.activities { end(activity) }
        }
        Task { await register() }
    }

    /// `opened` when the app just came to the foreground, which also brings back one the user swiped away.
    func show(_ newState: LockScreenState?, opened: Bool) {
        state = newState
        if opened {
            isAllowed = authorization.areActivitiesEnabled
            allowsFrequentUpdates = authorization.frequentPushesEnabled
            if UIApplication.shared.applicationState != .background { wasDismissed = false }
        }
        guard let newState else {
            for activity in running { end(activity) }
            Task { await register() }
            return
        }
        let now = Date()
        let current = running.last
        let step = liveActivityStep(
            isOn: isOn && isAllowed && !wasDismissed,
            inForeground: UIApplication.shared.applicationState != .background,
            runningSince: current.map { Date(timeIntervalSince1970: Double($0.attributes.startedAt)) },
            now: now
        )
        let content = ActivityContent(state: newState, staleDate: newState.changesAt(after: now))
        switch step {
        case .none: break
        case .update:
            if let current { Task { await current.update(content) } }
        case .start, .restart:
            do {
                let started = try GlucoseActivity.request(
                    attributes: GlucoseActivityAttributes(startedAt: Int(now.timeIntervalSince1970)), content: content, pushType: .token
                )
                startProblem = nil
                if let current { end(current) }
                follow(started)
            } catch {
                logDiagnostic("liveActivity", error)
                startProblem = error.localizedDescription
                if let current { Task { await current.update(content) } }
            }
        }
        Task { await register() }
    }

    /// Sends the server the whole picture when it changed, and once a day in case the server lost it.
    func register() async {
        guard !isRegistering, let configuration = SyncSettingsStore().configuration() else { return }
        isRegistering = true
        let background = UIApplication.shared.beginBackgroundTask()
        defer {
            isRegistering = false
            UIApplication.shared.endBackgroundTask(background)
        }
        let client = SyncClient(configuration: configuration, transport: URLSessionTransport())
        do {
            // Again until nothing changed while the last request was under way.
            while let registration = currentRegistration() {
                if let registered, registered.0 == registration, registered.1 == configuration, Date().timeIntervalSince(registered.2) < 86400 { return }
                reply = try await client.registerLiveActivity(registration)
                registered = (registration, configuration, Date())
                serverProblem = nil
                defaults.set(true, forKey: Key.isOnServer)
            }
            if defaults.bool(forKey: Key.isOnServer) {
                try await client.removeLiveActivity(deviceId: deviceId)
                defaults.set(false, forKey: Key.isOnServer)
                registered = nil
                reply = nil
            }
        } catch {
            logDiagnostic("liveActivityRegistration", error)
            serverProblem = if case SyncError.server(status: 404, _) = error {
                "The Sync Server is an older version without Live Activities."
            } else {
                error.sugarbarMessage
            }
        }
    }

    /// Nil when it is off: the server then forgets this iPhone.
    private func currentRegistration() -> LiveActivityRegistration? {
        guard isOn, isAllowed else { return nil }
        // Without its token a new one cannot be pushed to yet; the server keeps to the one before until then.
        let current = running.last { $0.pushToken != nil }
        return LiveActivityRegistration(
            deviceId: deviceId,
            environment: PushRegistration.apsEnvironment,
            frequentUpdates: allowsFrequentUpdates,
            startToken: GlucoseActivity.pushToStartToken.map(hex),
            running: current.flatMap { activity in
                activity.pushToken.map { .init(id: activity.id, token: hex($0), startedAt: activity.attributes.startedAt) }
            },
            // One without its token yet is on the way; starting another would leave two.
            mayStart: !wasDismissed && running.allSatisfy { $0.pushToken != nil } && state != nil
        )
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
