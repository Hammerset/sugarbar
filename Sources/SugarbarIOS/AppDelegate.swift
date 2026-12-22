@preconcurrency import BackgroundTasks
import SugarbarCore
import SugarbarUI
import UIKit

let backgroundRefreshTaskIdentifier = "com.sugarbar.Sugarbar.refresh"

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        ForegroundNotificationPresenter.shared.install()
        removeRetiredSecrets()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundRefreshTaskIdentifier, using: nil) { task in
            handleBackgroundRefresh(task as! BGAppRefreshTask)
        }
        scheduleBackgroundRefresh()
        #if DEBUG && targetEnvironment(simulator)
        if let scenario = LockScreenDemo.scenario {
            LockScreenDemo.run(scenario)
            return true
        }
        #endif
        LiveActivityController.shared.observe()
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRegistration.received(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        logDiagnostic("remoteNotifications", error)
    }

    /// An Alert pushed by the server may wake the app; a fresh poll brings the widget up to date with it.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        switch await GlucoseViewModel.shared.pollOnce(includingInsulin: false) {
        case .success: .newData
        case .rateLimited, .transientFailure: .failed
        }
    }
}

// Best-effort only — iOS may defer, coalesce, or skip BGAppRefreshTask entirely, especially overnight.
func scheduleBackgroundRefresh() {
    let request = BGAppRefreshTaskRequest(identifier: backgroundRefreshTaskIdentifier)
    request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    do {
        try BGTaskScheduler.shared.submit(request)
    } catch {
        logDiagnostic("scheduleBackgroundRefresh", error)
    }
}

private func handleBackgroundRefresh(_ task: BGAppRefreshTask) {
    scheduleBackgroundRefresh()
    let poll = Task {
        let outcome = await GlucoseViewModel.shared.pollOnce(includingInsulin: false)
        switch outcome {
        case .success:
            task.setTaskCompleted(success: true)
        case .rateLimited, .transientFailure:
            task.setTaskCompleted(success: false)
        }
    }
    task.expirationHandler = {
        poll.cancel()
    }
}
