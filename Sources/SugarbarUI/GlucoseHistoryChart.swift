import Charts
import SwiftUI
import SugarbarCore

/// A platform-neutral history chart: readings against the reference range, with
/// threshold lines, the latest point highlighted, insulin doses and meals marked
/// along the floor with insulin activity in its own lane above them, an optional
/// dashed Forecast past the latest Reading, and drag-to-inspect selection.
public struct GlucoseHistoryChart: View {
    private let series: [Reading]
    private let segments: [[Reading]]
    private let envelope: [[GlucoseEnvelope]]
    private let doses: [InsulinDose]
    private let meals: [Meal]
    private let forecast: [ForecastPoint]
    private let reviewedForecast: [ForecastPoint]
    private let insulinActivity: [InsulinActivityPoint]
    private let activityTop: Double
    private let thresholds: Thresholds
    private let latest: Reading?
    private let valueTint: Color
    private let xDomain: ClosedRange<Date>
    private let markerBucket: TimeInterval?
    @Binding private var selectedDate: Date?

    public init(
        series: [Reading],
        doses: [InsulinDose] = [],
        meals: [Meal] = [],
        forecast: [ForecastPoint] = [],
        reviewedForecast: [ForecastPoint] = [],
        insulinActivity: [InsulinActivityPoint] = [],
        thresholds: Thresholds,
        latest: Reading?,
        valueTint: Color,
        xDomain: ClosedRange<Date>,
        markerBucket: TimeInterval? = nil,
        selectedDate: Binding<Date?>
    ) {
        let span = xDomain.upperBound.timeIntervalSince(xDomain.lowerBound)
        self.series = downsample(series, maxPoints: maxLinePoints)
        if span > 7 * 86400 + 60 {
            self.segments = []
            self.envelope = glucoseEnvelope(series, over: xDomain, slices: span > 31 * 86400 ? Int(span / 86400) : 120)
        } else {
            self.segments = splitAtGaps(self.series, gap: max(30 * 60, 5 * span / Double(maxLinePoints)))
            self.envelope = []
        }
        self.doses = markerBucket.map { aggregateDoses(doses, bucket: $0) } ?? doses
        self.meals = markerBucket.map { aggregateMeals(meals, bucket: $0) } ?? meals
        self.forecast = forecast
        self.reviewedForecast = reviewedForecast
        self.insulinActivity = insulinActivity
        self.activityTop = max(insulinActivity.map(\.unitsPerHour).max() ?? 0, minimumActivityScale)
        self.thresholds = thresholds
        self.latest = latest
        self.valueTint = valueTint
        self.xDomain = xDomain
        self.markerBucket = markerBucket
        self._selectedDate = selectedDate
    }

    public var body: some View {
        if series.isEmpty {
            emptyState
        } else {
            chart
        }
    }

    private var emptyState: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4))
            Text("No recent history")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(height: 180)
    }

    private var chart: some View {
        Chart {
            RectangleMark(
                yStart: .value("In-range low", thresholds.low),
                yEnd: .value("In-range high", thresholds.high)
            )
            .foregroundStyle(.green.opacity(0.12))

            ForEach(thresholdLines, id: \.value) { line in
                RuleMark(y: .value("Threshold", line.value))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .foregroundStyle(line.color.opacity(0.4))
            }

            insulinActivityMarks(baseline: activityBaseline)

            ForEach(segments.indices, id: \.self) { index in
                ForEach(segments[index], id: \.timestamp) { reading in
                    LineMark(
                        x: .value("Time", reading.timestamp),
                        y: .value("mmol/L", reading.value),
                        series: .value("Segment", index)
                    )
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: isMultiDay ? 1 : 2))
                    .foregroundStyle(.primary)
                }
            }

            ForEach(envelope.indices, id: \.self) { index in
                ForEach(envelope[index], id: \.start) { slice in
                    AreaMark(
                        x: .value("Time", slice.middle),
                        yStart: .value("Lowest", slice.low),
                        yEnd: .value("Highest", slice.high),
                        series: .value("Band", "range-\(index)")
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(.primary.opacity(0.15))
                    LineMark(
                        x: .value("Time", slice.middle),
                        y: .value("mmol/L", slice.mean),
                        series: .value("Band", "mean-\(index)")
                    )
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .foregroundStyle(.primary)
                }
            }

            ForEach(forecast, id: \.date) { point in
                AreaMark(
                    x: .value("Time", point.date),
                    yStart: .value("Forecast low", min(max(point.lower, glucoseFloor), yDomain.upperBound)),
                    yEnd: .value("Forecast high", min(max(point.upper, glucoseFloor), yDomain.upperBound)),
                    series: .value("Segment", "forecast-range")
                )
                .foregroundStyle(Color.primary.opacity(0.1))
            }

            ForEach(forecast, id: \.date) { point in
                LineMark(
                    x: .value("Time", point.date),
                    y: .value("mmol/L", point.value),
                    series: .value("Segment", "forecast")
                )
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 4]))
                .foregroundStyle(Color.primary.opacity(0.7))
            }

            ForEach(reviewedForecast, id: \.date) { point in
                LineMark(
                    x: .value("Time", point.date),
                    y: .value("mmol/L", point.value),
                    series: .value("Segment", "reviewed-forecast")
                )
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, dash: [1, 4]))
                .foregroundStyle(claudeReviewTint)
            }

            if let latest {
                PointMark(
                    x: .value("Time", latest.timestamp),
                    y: .value("mmol/L", latest.value)
                )
                .foregroundStyle(valueTint)
            }

            ForEach(doses) { dose in
                let isHovered = hoveredDoses.contains(dose)
                PointMark(
                    x: .value("Time", dose.timestamp),
                    y: .value("mmol/L", doseBaseline(dose.kind))
                )
                .symbol(dose.kind == .bolus ? .circle : .diamond)
                .symbolSize(isHovered ? 110 : (dose.kind == .bolus ? 50 : 60))
                .foregroundStyle(dose.kind.tint)
                .annotation(position: .top, spacing: 1) {
                    if showsMarkerLabels, let label = doseLabels[dose.id] {
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(dose.kind.tint)
                    }
                }
            }

            ForEach(meals) { meal in
                let isHovered = hoveredMeals.contains(meal)
                PointMark(
                    x: .value("Time", meal.timestamp),
                    y: .value("mmol/L", mealBaseline)
                )
                .symbol(.square)
                .symbolSize(isHovered ? 110 : 55)
                .foregroundStyle(mealTint)
                .annotation(position: .trailing, spacing: 3, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                    if showsMarkerLabels, let label = mealLabels[meal.id] {
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(mealTint)
                    }
                }
            }

            if let point = hoveredForecastPoint {
                forecastSelectionMarks(for: point)
            } else if let selected = nearestReading(to: selectedDate, in: series) {
                selectionMarks(for: selected, doses: hoveredDoses, meals: hoveredMeals)
            }
        }
        .chartXSelection(value: $selectedDate)
        .chartXScale(domain: displayDomain)
        .chartXAxis {
            AxisMarks(values: xAxis.values) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel(format: xAxis.format, anchor: isMultiDay ? .topLeading : nil)
            }
        }
        .chartYScale(domain: yDomain)
        .chartYAxis {
            let floor = glucoseFloor
            AxisMarks { value in
                if insulinActivity.isEmpty || (value.as(Double.self) ?? 0) >= floor {
                    AxisGridLine()
                    AxisTick()
                    AxisValueLabel()
                }
            }
        }
        .frame(height: 180)
    }

    /// Doses and meals close enough to the hovered time join the selection tooltip.
    private var hoveredDoses: [InsulinDose] {
        guard let selectedDate else { return [] }
        return insulinDoses(near: selectedDate, in: doses, tolerance: hoverTolerance)
    }

    private var hoveredMeals: [Meal] {
        guard let selectedDate else { return [] }
        return SugarbarCore.meals(near: selectedDate, in: meals, tolerance: hoverTolerance)
    }

    /// Past the latest Reading the hover reads the Forecast, never a measured value.
    private var hoveredForecastPoint: ForecastPoint? {
        guard let selectedDate, let start = forecast.first?.date,
              selectedDate.timeIntervalSince(start) > forecastStep / 2
        else { return nil }
        return forecast.min { abs($0.date.timeIntervalSince(selectedDate)) < abs($1.date.timeIntervalSince(selectedDate)) }
    }

    private var displayDomain: ClosedRange<Date> {
        guard let end = forecast.last?.date, end > xDomain.upperBound else { return xDomain }
        return xDomain.lowerBound...end
    }

    private var span: TimeInterval { xDomain.upperBound.timeIntervalSince(xDomain.lowerBound) }

    private var displaySpan: TimeInterval { displayDomain.upperBound.timeIntervalSince(displayDomain.lowerBound) }

    private var isMultiDay: Bool { span > 86400 + 60 }

    private var hoverTolerance: TimeInterval { displaySpan / 60 }

    private var showsMarkerLabels: Bool { markerBucket == nil }

    /// About a label's width in time, so markers closer than that share one label.
    private var labelTolerance: TimeInterval { displaySpan / 20 }

    private var doseLabels: [InsulinDose.ID: String] {
        var labels: [InsulinDose.ID: String] = [:]
        for kind in [InsulinKind.bolus, .basal] {
            for group in labelGroups(doses.filter { $0.kind == kind }, at: \.timestamp, within: labelTolerance) {
                labels[group[0].id] = group.map { formatUnits($0.units) }.joined(separator: " + ")
            }
        }
        return labels
    }

    private var mealLabels: [Meal.ID: String] {
        Dictionary(labelGroups(meals, at: \.timestamp, within: labelTolerance).map { group in
            (group[0].id, group.map { formatGrams($0.carbsGrams) }.joined(separator: " + ") + " g")
        }) { first, _ in first }
    }

    private var xAxis: (values: AxisMarkValues, format: Date.FormatStyle) {
        let days = displaySpan / 86400
        let dayMonth = Date.FormatStyle.dateTime.day().month(.abbreviated)
        switch days {
        case ...0.26: return (.stride(by: .hour), .dateTime.hour())
        case ...0.51: return (.stride(by: .hour, count: 2), .dateTime.hour())
        case ...1.26: return (.stride(by: .hour, count: 4), .dateTime.hour())
        case ...7.01: return (.stride(by: .day), .dateTime.weekday(.abbreviated))
        case ...14.01: return (.stride(by: .day, count: 4), dayMonth)
        case ...30.01: return (.stride(by: .day, count: 7), dayMonth)
        default: return (.stride(by: .month), .dateTime.month(.abbreviated))
        }
    }

    private var pointTimeFormat: Date.FormatStyle {
        isMultiDay ? .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute() : .dateTime.hour().minute()
    }

    /// Pooled markers stand for a whole bucket, so they are labelled by its date rather than a time.
    private var markerTimeFormat: Date.FormatStyle {
        switch markerBucket {
        case nil: .dateTime.hour().minute()
        case let bucket? where bucket < 86400: .dateTime.weekday(.abbreviated).hour()
        default: .dateTime.day().month(.abbreviated)
        }
    }

    private func nearestReading(to date: Date?, in series: [Reading]) -> Reading? {
        guard let date else { return nil }
        return SugarbarCore.nearestReading(to: date, in: series)
    }

    /// Scaled to the busiest moment shown, but never so far that a small Bolus fills the lane.
    @ChartContentBuilder
    private func insulinActivityMarks(baseline: Double) -> some ChartContent {
        let scale = (activityLaneHeight - 0.3) / activityTop
        ForEach(insulinActivity, id: \.date) { point in
            AreaMark(
                x: .value("Time", point.date),
                yStart: .value("No activity", baseline),
                yEnd: .value("Insulin activity", baseline + point.unitsPerHour * scale),
                series: .value("Segment", "insulin-activity")
            )
            .foregroundStyle(InsulinKind.bolus.tint.opacity(0.2))
            .accessibilityHidden(true)
        }
        ForEach(insulinActivity, id: \.date) { point in
            LineMark(
                x: .value("Time", point.date),
                y: .value("Insulin activity", baseline + point.unitsPerHour * scale),
                series: .value("Segment", "insulin-activity-line")
            )
            .lineStyle(StrokeStyle(lineWidth: 1))
            .foregroundStyle(InsulinKind.bolus.tint.opacity(0.7))
            .accessibilityLabel(Text(point.date, format: .dateTime.hour().minute()))
            .accessibilityValue(Text(activityText(point)))
        }
    }

    @ChartContentBuilder
    private func selectionMarks(for reading: Reading, doses: [InsulinDose], meals: [Meal]) -> some ChartContent {
        RuleMark(x: .value("Time", reading.timestamp))
            .lineStyle(StrokeStyle(lineWidth: 1))
            .foregroundStyle(.secondary.opacity(0.5))
            .annotation(position: .top, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                Text("\(formatMmolPerL(reading.value)) mmol/L")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
            }
            .annotation(position: .bottom, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(reading.timestamp, format: pointTimeFormat)
                        .foregroundStyle(.secondary)
                    if let activity = activity(at: reading.timestamp) {
                        Text(activityText(activity))
                            .foregroundStyle(InsulinKind.bolus.tint)
                    }
                    ForEach(doses) { dose in
                        Text("\(dose.timestamp, format: markerTimeFormat) · \(formatUnits(dose.units)) u · \(dose.insulinName ?? dose.kind.label)\(dose.isManual ? " · entered" : dose.pen?.awaitsAnswer == true ? " · priming or Dose?" : "")")
                            .fontWeight(.semibold)
                            .foregroundStyle(dose.kind.tint)
                    }
                    ForEach(meals) { meal in
                        Text("\(meal.timestamp, format: markerTimeFormat) · \(formatGrams(meal.carbsGrams)) g · \(meal.summary)")
                            .fontWeight(.semibold)
                            .foregroundStyle(mealTint)
                    }
                }
                .font(.caption2)
                .fixedSize()
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.background, in: RoundedRectangle(cornerRadius: 4))
            }

        PointMark(
            x: .value("Time", reading.timestamp),
            y: .value("mmol/L", reading.value)
        )
        .foregroundStyle(Band(mmolPerL: reading.value, thresholds: thresholds).tint)
        .symbolSize(80)
    }

    @ChartContentBuilder
    private func forecastSelectionMarks(for point: ForecastPoint) -> some ChartContent {
        RuleMark(x: .value("Time", point.date))
            .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
            .foregroundStyle(.secondary.opacity(0.5))
            .annotation(position: .top, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                Text("Forecast ≈ \(formatMmolPerL(point.value))\(reviewedText(at: point.date)) mmol/L")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
            }
            .annotation(position: .bottom, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(point.date, format: .dateTime.hour().minute())
                        .foregroundStyle(.secondary)
                    if let activity = activity(at: point.date) {
                        Text(activityText(activity))
                            .foregroundStyle(InsulinKind.bolus.tint)
                    }
                }
                .font(.caption2)
                .fixedSize()
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.background, in: RoundedRectangle(cornerRadius: 4))
            }

        PointMark(
            x: .value("Time", point.date),
            y: .value("mmol/L", point.value)
        )
        .symbol(Circle().strokeBorder(lineWidth: 1.5))
        .foregroundStyle(.secondary)
        .symbolSize(60)
    }

    private func reviewedText(at date: Date) -> String {
        reviewedForecast.first { $0.date == date }.map { ", reviewed ≈ \(formatMmolPerL($0.value))" } ?? ""
    }

    private var thresholdLines: [(value: Double, color: Color)] {
        [
            (thresholds.urgentLow, .red),
            (thresholds.low, .green),
            (thresholds.high, .green),
            (thresholds.urgentHigh, .red),
        ]
    }

    /// Doses and meals sit in a strip below the glucose range so their markers never collide with
    /// the line. A bolus is usually logged at mealtime, so meals get their own row when both exist.
    private var yDomain: ClosedRange<Double> {
        let values = series.map(\.value) + forecast.map(\.value) + reviewedForecast.map(\.value)
        let low = min(values.min() ?? thresholds.urgentLow, thresholds.urgentLow) - 0.5
        let high = max(values.max() ?? thresholds.urgentHigh, thresholds.urgentHigh) + 0.5
        // The activity lane needs its full height, so the scale may then start below zero; the axis leaves that part blank.
        return (insulinActivity.isEmpty ? max(0, low - stripHeight) : low - stripHeight)...high
    }

    private var glucoseFloor: Double { yDomain.lowerBound + stripHeight }

    private var stripHeight: Double { markerStripHeight + (insulinActivity.isEmpty ? 0 : activityLaneHeight) }

    private var activityBaseline: Double { yDomain.lowerBound + markerStripHeight }

    /// The point nearest `date`; nil when insulin is hardly acting then.
    private func activity(at date: Date) -> InsulinActivityPoint? {
        insulinActivity
            .min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { $0.unitsPerHour >= 0.05 ? $0 : nil }
    }

    private func activityText(_ point: InsulinActivityPoint) -> String {
        "Insulin acting \(formatUnits((point.unitsPerHour * 10).rounded() / 10)) u/h"
    }

    private var markerStripHeight: Double {
        let rows = doseRows + (meals.isEmpty ? 0 : 1)
        return rows == 0 ? 0 : 1.4 + Double(rows - 1) * rowHeight
    }

    /// Pooled Bolus and Basal markers share a bucket's midpoint, so Basal gets its own row.
    private var doseRows: Int {
        guard !doses.isEmpty else { return 0 }
        return markerBucket != nil && Set(doses.map(\.kind)).count > 1 ? 2 : 1
    }

    private var rowHeight: Double { 1.0 }

    private func doseBaseline(_ kind: InsulinKind) -> Double {
        let row = (meals.isEmpty ? 0 : 1) + (doseRows == 2 && kind == .basal ? 1 : 0)
        return yDomain.lowerBound + 0.35 + Double(row) * rowHeight
    }

    private var mealBaseline: Double { yDomain.lowerBound + 0.35 }
}

private let maxLinePoints = 600
/// In mmol/L of the chart's scale.
private let activityLaneHeight = 2.5
/// Units per hour; about the peak of a 3 u Bolus.
private let minimumActivityScale = 1.0

public let mealTint: Color = .orange
public let claudeReviewTint: Color = .teal

public extension InsulinKind {
    var tint: Color {
        switch self {
        case .bolus: .blue
        case .basal: .purple
        }
    }

    var label: String {
        switch self {
        case .bolus: "bolus"
        case .basal: "basal"
        }
    }
}
