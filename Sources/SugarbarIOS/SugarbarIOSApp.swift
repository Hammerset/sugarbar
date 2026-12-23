import SwiftUI

@main
struct SugarbarIOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = GlucoseViewModel.shared

    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if let demo = PenScanDemo.model {
                TrendsView(model: demo)
            } else {
                RootView(model: model)
            }
            #else
            RootView(model: model)
            #endif
        }
    }
}
