#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import Foundation
import SugarbarCore
import SugarbarUI
import WidgetKit

/// Made-up glucose on the Simulator's Lock Screen, for looking at the Live Activity and the widget without a sign-in:
/// launch with `-lockScreenDemo live` (or `stale`, `soonStale`, `low`, `noForecast`, `warmUp`).
enum LockScreenDemo {
    static var scenario: String? { UserDefaults.standard.string(forKey: "lockScreenDemo") }

    static func run(_ scenario: String) {
        let now = Date()
        let age: TimeInterval = switch scenario {
        case "stale": 23 * 60
        case "soonStale": 2.6 * 60
        default: 40
        }
        let end = now.addingTimeInterval(-age)
        let level = scenario == "low" ? -1.0 : 2.6
        let readings = scenario == "warmUp" ? [] : stride(from: 4 * 3600.0, through: 0, by: -60).map { (back: Double) -> Reading in
            let hours: Double = -back / 3600
            let lunch: Double = 2.4 * exp(-pow(hours + 2.6, 2) / 0.5)
            let rise: Double = 0.8 * exp(-pow(hours, 2) / 0.12)
            let value: Double = 3.6 + level + lunch + rise
            return Reading(value: value, timestamp: end.addingTimeInterval(-back), trend: .rising)
        }
        var settings = Settings.default
        if scenario != "noForecast" { settings.therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10) }
        let activation = now.addingTimeInterval(scenario == "warmUp" ? -20 * 60 : -3 * 86400)
        let prediction = forecast(
            readings: readings,
            doses: [InsulinDose(kind: .bolus, units: 4.5, timestamp: end.addingTimeInterval(-25 * 60), insulinName: nil, deviceName: nil)],
            meals: [Meal(timestamp: end.addingTimeInterval(-20 * 60), carbsGrams: 50, summary: "Demo")],
            therapy: settings.therapy, thresholds: settings.thresholds, sensorActivation: activation, now: end
        )
        // Built as of the Reading, like the last push before pushes stopped.
        let state = lockScreenState(
            readings: readings, sensorActivation: activation, forecast: prediction, settings: settings, now: readings.isEmpty ? now : end
        )
        UserDefaultsGraphSnapshotStore().save(GraphSnapshot(latest: readings.last, history: readings, sensorActivation: activation))
        LockScreenStateStore().save(state)
        WidgetCenter.shared.reloadAllTimelines()
        Task {
            // Only an app in the foreground may start one, and this runs during launch.
            try? await Task.sleep(for: .seconds(1))
            for activity in Activity<GlucoseActivityAttributes>.activities { await activity.end(nil, dismissalPolicy: .immediate) }
            do {
                _ = try Activity.request(
                    attributes: GlucoseActivityAttributes(startedAt: Int(now.timeIntervalSince1970)),
                    content: ActivityContent(state: state, staleDate: state.changesAt(after: now))
                )
            } catch {
                logDiagnostic("lockScreenDemo", error)
            }
        }
    }
}
#endif
