import SugarbarCore
import SugarbarUI
import SwiftUI

struct RootView: View {
    let model: GlucoseViewModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var choosesLater = false

    var body: some View {
        Group {
            if model.needsDisclaimer {
                DisclaimerView { model.acknowledgeDisclaimer() }
            } else if model.isSignedIn {
                TrendsView(model: model)
            } else {
                SignInView(model: model)
            }
        }
        .alert(GatedStorage.emptyStorageTitle, isPresented: .constant(model.needsEmptyStorageChoice && !choosesLater)) {
            Button("Start with Defaults", role: .destructive) { model.startWithEmptyStorage() }
            Button("Not Now", role: .cancel) { choosesLater = true }
        } message: {
            Text(GatedStorage.emptyStorageMessage
                + " Until you start with default Settings and no Meals, changes to Settings and Meals are not saved and Sync is paused.")
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard model.isSignedIn else { return }
            if phase == .active {
                model.start()
            } else {
                model.stop()
            }
        }
    }
}
