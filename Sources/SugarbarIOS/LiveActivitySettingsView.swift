import SugarbarCore
import SugarbarUI
import SwiftUI

struct LiveActivitySettingsView: View {
    let model: GlucoseViewModel
    private let controller = LiveActivityController.shared

    var body: some View {
        Form {
            Section {
                Toggle("Show on the Lock Screen", isOn: Binding(get: { controller.isOn }, set: { controller.setOn($0) }))
                    .disabled(!controller.isOn && !model.sync.isEnabled)
                if !status.isEmpty { Text(status) }
            } footer: {
                Text("Glucose with its trend, insulin and carbs on board, the last 4 hours and the Forecast, on the Lock Screen and in the Dynamic Island. Anyone who sees your Lock Screen sees them too.\n\nThe Sync Server updates it while the app is closed. iOS decides how quickly updates arrive. A Reading over 5 minutes old turns grey, with its age and without a Forecast. Every 8 hours at most a new one has to start, which iOS announces with a banner unless you opened the app in between.\n\nIf you swipe it away, it stays away until you open Sugarbar. If you force-quit Sugarbar, the next one stops updating until you open it.")
            }
        }
        .navigationTitle("Lock Screen")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var status: String {
        guard model.sync.isEnabled else { return "Turn on Sync first: the server is what keeps this up to date while the app is closed." }
        guard controller.isOn else { return "" }
        if !controller.isAllowed { return "Live Activities are off for Sugarbar. Turn them on in the Settings app under Apps › Sugarbar." }
        if let problem = controller.startProblem ?? controller.serverProblem { return problem }
        guard let reply = controller.reply else { return "" }
        if !reply.pushes { return "The Sync Server is not set up to push glucose, so this only updates while the app is open." }
        if let error = reply.lastError { return "The last update from the server failed: \(error)" }
        if !controller.allowsFrequentUpdates {
            return "Frequent Updates are off, so this will often be out of date. Turn them on in the Settings app under Apps › Sugarbar › Live Activities."
        }
        return "The server keeps this up to date."
    }
}
