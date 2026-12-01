import SwiftUI

@main
struct SugarbarIOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = GlucoseViewModel.shared

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}
