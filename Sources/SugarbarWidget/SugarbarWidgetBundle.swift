import WidgetKit
import SwiftUI

@main
struct SugarbarWidgetBundle: WidgetBundle {
    var body: some Widget {
        GlucoseWidget()
        GlucoseLiveActivity()
    }
}
