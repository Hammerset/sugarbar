import SugarbarCore
import SugarbarUI
import SwiftUI
import WidgetKit

/// Value, arrow, what is on board and the graph while the Reading is fresh. Once it is Stale the age takes the place of
/// what is on board, and the Forecast is gone.
struct LockScreenRectangularView: View {
    let entry: GlucoseEntry

    var body: some View {
        // Fixed sizes: iOS enlarges the text styles in this family, and the figures would not fit next to the value.
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(entry.content.text ?? "—")
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .fixedSize()
                if let symbol = entry.content.trendSymbol {
                    Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                }
                Spacer(minLength: 2)
                detail
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.trailing)
            }
            if let glance = entry.lockScreen, !glance.history.isEmpty {
                LockScreenGraph(glance: glance, isMonochrome: true)
            } else if let value = entry.content.value {
                Gauge(value: clamped(value), in: entry.thresholds.urgentLow...entry.thresholds.urgentHigh) {
                    EmptyView()
                }
                .gaugeStyle(.accessoryLinear)
            }
        }
        .opacity(isStale ? 0.7 : 1)
        .containerBackground(.clear, for: .widget)
    }

    @ViewBuilder
    private var detail: some View {
        switch entry.content {
        case .warmingUp:
            Text("Warming up")
        case .empty:
            Text("No data")
        case .stale:
            if let timestamp = entry.latest?.timestamp {
                Label { Text(timestamp, style: .relative) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .accessibilityLabel("No recent data")
            }
        case .live:
            if let insulin = entry.lockScreen?.insulinOnBoard, let carbs = entry.lockScreen?.carbsOnBoard {
                LockScreenOnBoard(insulin: insulin, carbs: carbs, isStacked: true)
            } else if let timestamp = entry.latest?.timestamp {
                Text(timestamp, style: .relative)
            }
        }
    }

    private var isStale: Bool {
        if case .stale = entry.content { return true }
        return false
    }

    private func clamped(_ value: Double) -> Double {
        min(max(value, entry.thresholds.urgentLow), entry.thresholds.urgentHigh)
    }
}
