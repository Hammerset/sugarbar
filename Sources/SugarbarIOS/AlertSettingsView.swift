import SwiftUI
import SugarbarCore
import SugarbarUI

struct AlertSettingsView: View {
    let model: GlucoseViewModel
    @State private var alerts: AlertSettings
    @State private var testResult: String?
    @State private var isSendingTest = false

    init(model: GlucoseViewModel) {
        self.model = model
        _alerts = State(initialValue: model.settings.alerts)
    }

    var body: some View {
        Form {
            Section {
                AlertSettingsRows(settings: $alerts, lowThreshold: model.settings.thresholds.low)
            } footer: {
                Text(AlertSettingsRows.footer)
            }
            Section {
                Text(serverAlertsText)
                if model.sync.isEnabled {
                    Button(isSendingTest ? "Sending…" : "Send Test Alert") { Task { await sendTest() } }
                        .disabled(isSendingTest)
                    Button("Send Test Heading Low") { Task { await sendTest(headingLow: true) } }
                        .disabled(isSendingTest)
                }
                if let testResult { Text(testResult).foregroundStyle(.secondary) }
            } header: {
                Text("When the app is closed")
            } footer: {
                Text("The Sync Server checks LibreLinkUp every minute and sends these alerts to this iPhone. While it does, the app posts none of its own, so you are not alerted twice.")
            }
        }
        .navigationTitle("Alerts")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.settings.alerts) { _, saved in alerts = saved }
        .onChange(of: alerts) { _, newValue in
            model.updateSettings { $0.alerts = newValue }
        }
    }

    private var serverAlertsText: String {
        guard model.sync.isEnabled else { return "Turn on Sync to get alerts from the server while the app is closed." }
        guard let status = model.serverAlerts else { return "The server has not reported on alerts yet." }
        guard let reference = PushRegistration.reference, status.devices.contains(reference) else {
            return "This iPhone is not registered with the server for alerts yet. Allow notifications and open the app again."
        }
        if serverOwnsAlerts(status, deviceReference: reference, now: Date()) {
            let checked = status.checkedDate.map { " Last checked \($0.formatted(date: .omitted, time: .shortened))." } ?? ""
            return "The server sends this iPhone's alerts, also while the app is closed.\(checked)"
        }
        let reason = status.message ?? "it has not checked in recently"
        return "The server cannot send alerts right now: \(reason). This iPhone alerts on its own, which iOS only lets it do reliably while the app is open."
    }

    private func sendTest(headingLow: Bool = false) async {
        isSendingTest = true
        defer { isSendingTest = false }
        await PushRegistration.registerIfNeeded(force: true)
        guard let configuration = SyncSettingsStore().configuration() else { return }
        do {
            let results = try await SyncClient(configuration: configuration, transport: URLSessionTransport()).sendTestPush(headingLow: headingLow)
            testResult = results.isEmpty ? "No device is registered on the server." : results.map(\.result).joined(separator: ", ")
        } catch {
            testResult = error.sugarbarMessage
        }
    }
}
