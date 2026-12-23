import AppKit
import SugarbarCore
import SugarbarUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private let storage = MacStorage.prepare()
    private lazy var model = GlucoseModel(
        platform: .init(signedOutMessage: "Open Settings to sign in", pollsWhileSignedOut: true),
        settingsStore: storage.settings,
        mealStore: storage.meals,
        foodStore: storage.foods,
        noteStore: storage.notes,
        historyStore: storage.history,
        storageGate: storage.gate,
        alerter: GlucoseAlerter(allowsTimeSensitive: false)
    )
    private let launchAtLogin = SMAppServiceLaunchAtLogin()
    private let settingsWindow = ManagedWindow(title: "Sugarbar Settings")
    private let disclaimerWindow = ManagedWindow(title: "Welcome to Sugarbar")
    private let mealWindow = ManagedWindow(title: "Meals")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard storage.confirmEmptyStorageIfNeeded() else {
            NSApp.terminate(nil)
            return
        }
        ForegroundNotificationPresenter.shared.install()
        removeRetiredSecrets()
        statusItemController = StatusItemController(
            model: model,
            onLogMeal: { [weak self] in self?.openMealLog(mode: .log) },
            onPlanMeal: { [weak self] in self?.openMealLog(mode: .plan) },
            onOpenSettings: { [weak self] in self?.openSettings() }
        )
        observeSleepWake()
        model.start()
        if model.needsDisclaimer { showDisclaimer() }
    }

    private func openSettings() {
        settingsWindow.show {
            SettingsView(model: model, launchAtLogin: launchAtLogin)
        }
    }

    private func openMealLog(mode: MealEntryMode) {
        mealWindow.show {
            MealLogWindow(model: model, mode: mode) { [weak self] in self?.openSettings() }
        }
    }

    private func showDisclaimer() {
        disclaimerWindow.show {
            DisclaimerView { [weak self] in
                guard let self else { return }
                model.acknowledgeDisclaimer()
                disclaimerWindow.close()
                if model.accountEmail == nil { openSettings() }
            }
        }
    }

    private func observeSleepWake() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(systemWillSleep),
                           name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(systemDidWake),
                           name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func systemWillSleep() { model.stop() }
    @objc private func systemDidWake() { model.start() }
}
