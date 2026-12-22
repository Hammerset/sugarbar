import SugarbarCore
import SugarbarUI
import SwiftUI
import WidgetKit

struct GlucoseLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GlucoseActivityAttributes.self) { context in
            LiveActivityLockScreenView(glance: glance(context))
                // iOS draws the card dark in both appearances, but can draw it with light-mode text while it changes over.
                .environment(\.colorScheme, .dark)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "sugarbar://open"))
        } dynamicIsland: { context in
            let glance = glance(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    GlucoseReadout(content: glance.content, size: 28)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let insulin = glance.insulinOnBoard, let carbs = glance.carbsOnBoard {
                        LockScreenOnBoard(insulin: insulin, carbs: carbs)
                            .font(.caption)
                            // Clear of the island's rounded corner.
                            .padding([.top, .trailing], 8)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        LockScreenAge(glance: glance).font(.caption2).foregroundStyle(.secondary)
                        LockScreenGraph(glance: glance).frame(height: 70)
                    }
                }
            } compactLeading: {
                CompactValue(content: glance.content)
            } compactTrailing: {
                if let symbol = glance.content.trendSymbol {
                    Image(systemName: symbol).foregroundStyle(glance.content.tint)
                } else if !glance.isLive {
                    Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.secondary)
                        .accessibilityLabel("No recent data")
                }
            } minimal: {
                CompactValue(content: glance.content)
            }
            .widgetURL(URL(string: "sugarbar://open"))
        }
    }

    private func glance(_ context: ActivityViewContext<GlucoseActivityAttributes>) -> LockScreenGlance {
        context.state.glance(at: Date(), isStale: context.isStale, staysFor: LiveActivityLifetime.shortestStaleDelay)
    }
}

private struct CompactValue: View {
    let content: BarContent

    var body: some View {
        if let text = content.text {
            Text(text)
                .fontWeight(.semibold)
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .foregroundStyle(content.tint)
        } else if let glyph = content.glyph {
            Image(systemName: glyph).foregroundStyle(content.tint)
        }
    }
}
