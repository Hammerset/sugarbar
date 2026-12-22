import Charts
import SugarbarCore
import SwiftUI

/// The last 4 hours of Readings and the dashed Forecast. Without a Forecast it ends at now.
public struct LockScreenGraph: View {
    private let glance: LockScreenGlance
    private let isMonochrome: Bool

    public init(glance: LockScreenGlance, isMonochrome: Bool = false) {
        self.glance = glance
        self.isMonochrome = isMonochrome
    }

    public var body: some View {
        let range = valueRange
        Chart {
            RectangleMark(
                yStart: .value("In-range low", glance.thresholds.low),
                yEnd: .value("In-range high", glance.thresholds.high)
            )
            .foregroundStyle(isMonochrome ? Color.primary.opacity(0.15) : .green.opacity(0.15))

            if !isMonochrome {
                RuleMark(y: .value("Low", glance.thresholds.low))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .foregroundStyle(Band.low.tint.opacity(0.6))
                RuleMark(y: .value("High", glance.thresholds.high))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .foregroundStyle(Band.high.tint.opacity(0.6))
            }

            if !isMonochrome {
                ForEach(glance.forecast, id: \.date) { point in
                    AreaMark(
                        x: .value("Time", point.date),
                        yStart: .value("Forecast low", clamped(point.lower, to: range)),
                        yEnd: .value("Forecast high", clamped(point.upper, to: range)),
                        series: .value("Line", "range")
                    )
                    .foregroundStyle(Color.primary.opacity(0.12))
                }
            }

            ForEach(glance.history.indices, id: \.self) { index in
                ForEach(glance.history[index], id: \.timestamp) { reading in
                    if glance.history[index].count == 1 {
                        PointMark(x: .value("Time", reading.timestamp), y: .value("mmol/L", reading.value))
                            .symbolSize(8)
                    } else {
                        LineMark(
                            x: .value("Time", reading.timestamp),
                            y: .value("mmol/L", reading.value),
                            series: .value("Line", index)
                        )
                        .lineStyle(StrokeStyle(lineWidth: isMonochrome ? 1.5 : 2, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            .foregroundStyle(glance.isLive ? Color.primary : Color.secondary)

            ForEach(glance.forecast, id: \.date) { point in
                LineMark(
                    x: .value("Time", point.date),
                    y: .value("mmol/L", clamped(point.value, to: range)),
                    series: .value("Line", "forecast")
                )
                .lineStyle(StrokeStyle(lineWidth: isMonochrome ? 1.5 : 2, lineCap: .round, dash: isMonochrome ? [2, 3] : [4, 4]))
                .foregroundStyle(Color.primary.opacity(0.7))
            }

            if glance.isLive, let latest = glance.history.last?.last {
                PointMark(x: .value("Time", latest.timestamp), y: .value("mmol/L", latest.value))
                    .symbolSize(isMonochrome ? 16 : 36)
                    .foregroundStyle(isMonochrome ? .primary : glance.content.tint)
            }
        }
        .chartXScale(domain: glance.graphDomain)
        .chartYScale(domain: range)
        .chartLegend(.hidden)
        .chartXAxis {
            if !isMonochrome {
                AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                    AxisGridLine().foregroundStyle(.quaternary)
                    AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                }
            }
        }
        .chartYAxis {
            if !isMonochrome {
                AxisMarks(position: .trailing, values: [glance.thresholds.low, glance.thresholds.high]) { value in
                    AxisValueLabel { value.as(Double.self).map { Text(formatMmolPerL($0)) } }
                }
            }
        }
        .accessibilityLabel(glance.forecast.isEmpty ? "Glucose over the last 4 hours" : "Glucose over the last 4 hours, and the Forecast")
    }

    private var valueRange: ClosedRange<Double> {
        let values = glance.history.joined().map(\.value) + glance.forecast.map(\.value)
        let low = min(values.min() ?? glance.thresholds.low, glance.thresholds.low) - 0.9
        let high = max(values.max() ?? glance.thresholds.high, glance.thresholds.high) + 0.9
        return max(0, low)...high
    }

    private func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

/// How old the Reading is, counting on by itself also when nothing updates the view any more.
public struct LockScreenAge: View {
    private let glance: LockScreenGlance

    public init(glance: LockScreenGlance) {
        self.glance = glance
    }

    public var body: some View {
        switch glance.content {
        case .warmingUp:
            if let ends = glance.warmUpEnds { Text("Sensor warming up until \(ends, style: .time)") } else { Text("Sensor warming up") }
        case .empty:
            Text("No data")
        case .live:
            if let readingAt = glance.readingAt { Text("\(readingAt, style: .relative) ago") }
        case .stale:
            if let readingAt = glance.readingAt { Text("No Recent Data · \(readingAt, style: .relative) old") }
        }
    }
}

/// Insulin and Carbs on Board; the caller leaves it out when they are withheld.
public struct LockScreenOnBoard: View {
    private let insulin: Double
    private let carbs: Double
    private let isStacked: Bool

    public init(insulin: Double, carbs: Double, isStacked: Bool = false) {
        self.insulin = insulin
        self.carbs = carbs
        self.isStacked = isStacked
    }

    public var body: some View {
        let layout = isStacked
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            HStack(spacing: 3) {
                Image(systemName: "syringe").imageScale(.small)
                Text("\(formatUnits(insulin)) u")
            }
            HStack(spacing: 3) {
                Image(systemName: "fork.knife").imageScale(.small)
                Text("\(formatGrams(carbs)) g")
            }
        }
        .monospacedDigit()
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Insulin on board \(formatUnits(insulin)) units, carbs on board \(formatGrams(carbs)) grams")
    }
}

/// The Live Activity on the Lock Screen: at most 160 points high, or iOS cuts it off.
public struct LiveActivityLockScreenView: View {
    private let glance: LockScreenGlance

    public init(glance: LockScreenGlance) {
        self.glance = glance
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                GlucoseReadout(content: glance.content, size: 34)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 1) {
                    if let insulin = glance.insulinOnBoard, let carbs = glance.carbsOnBoard {
                        LockScreenOnBoard(insulin: insulin, carbs: carbs)
                            .font(.subheadline.weight(.medium))
                    }
                    LockScreenAge(glance: glance)
                        .font(.caption)
                        .foregroundStyle(isOutdated ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .multilineTextAlignment(.trailing)
                    if let note {
                        Text(note).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            .frame(height: 48)
            LockScreenGraph(glance: glance)
                .frame(height: 82)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var isOutdated: Bool {
        if case .stale = glance.content { return true }
        return false
    }

    private var note: String? {
        guard glance.isLive else { return nil }
        if glance.forecast.isEmpty { return glance.needsTherapy ? "No forecast: set Therapy Settings" : "No forecast" }
        return glance.isUncertain ? "Forecast uncertain" : nil
    }
}
