import SwiftUI
import SugarbarCore

public struct AlertSettingsRows: View {
    @Binding private var settings: AlertSettings
    private let lowThreshold: Double
    @State private var notificationsDenied = false

    public init(settings: Binding<AlertSettings>, lowThreshold: Double) {
        _settings = settings
        self.lowThreshold = lowThreshold
    }

    public static let footer = "Alerts only fire when a fresh Reading arrives, so they can be late or missed if the device sleeps, goes offline or LibreLinkUp lags. Keep your sensor app's own alarms on."

    public var body: some View {
        Toggle("Low/high alerts", isOn: $settings.isEnabled)
            .onChange(of: settings.isEnabled) { _, isOn in
                guard isOn else { return }
                Task { notificationsDenied = await !GlucoseAlerter.requestAuthorization() }
            }
        if notificationsDenied {
            Text("Notifications are turned off for Sugarbar. Allow them in System Settings → Notifications.")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        if settings.isEnabled {
            ForEach(AlertLevel.allCases, id: \.self) { level in
                Toggle(level.label, isOn: levelBinding(level))
            }
            Stepper(
                "Repeat lows every \(minutes(settings.lowRepeatInterval)) min",
                value: minutesBinding(\.lowRepeatInterval),
                in: minuteRange,
                step: 5
            )
            Stepper(
                "Repeat highs every \(minutes(settings.highRepeatInterval)) min",
                value: minutesBinding(\.highRepeatInterval),
                in: minuteRange,
                step: 5
            )
            Toggle("Warn when heading low", isOn: $settings.predictsLow)
            if settings.predictsLow {
                Stepper(
                    "Below \(formatMmolPerL(predictedLowThreshold.wrappedValue)) mmol/L",
                    value: predictedLowThreshold,
                    in: AlertSettings.predictedLowThresholdRange,
                    step: 0.1
                )
                Stepper(
                    "Up to \(minutes(settings.predictedLowLead)) min ahead",
                    value: minutesBinding(\.predictedLowLead),
                    in: leadRange,
                    step: 5
                )
                Toggle("Repeat while heading low", isOn: $settings.predictedLowRepeats)
            }
            Toggle("Warn when heading high", isOn: $settings.predictsHigh)
            if settings.predictsHigh {
                Stepper(
                    "Up to \(minutes(settings.predictedHighLead)) min ahead",
                    value: minutesBinding(\.predictedHighLead),
                    in: leadRange,
                    step: 5
                )
            }
            Toggle("Warn when falling fast", isOn: $settings.predictsFallingFast)
            if settings.predictsFallingFast {
                Stepper(
                    "Projected under \(formatMmolPerL(settings.fallingFastThreshold)) mmol/L",
                    value: $settings.fallingFastThreshold,
                    in: AlertSettings.fallingFastThresholdRange,
                    step: 0.1
                )
                Stepper(
                    "Within \(minutes(settings.fallingFastWindow)) min",
                    value: minutesBinding(\.fallingFastWindow),
                    in: minutes(AlertSettings.fallingFastWindowRange.lowerBound)...minutes(AlertSettings.fallingFastWindowRange.upperBound),
                    step: 5
                )
            }
            Text("Early warnings use the Forecast, so they need Therapy Settings.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                if let until = settings.snoozedUntil, until > context.date {
                    LabeledContent("Snoozed until", value: until.formatted(date: .omitted, time: .shortened))
                    Button("Resume Alerts") { settings.snoozedUntil = nil }
                } else {
                    Button("Snooze for 1 Hour") { settings.snoozedUntil = Date().addingTimeInterval(60 * 60) }
                }
            }
        }
    }

    private var minuteRange: ClosedRange<Int> {
        minutes(AlertSettings.repeatIntervalRange.lowerBound)...minutes(AlertSettings.repeatIntervalRange.upperBound)
    }

    private var leadRange: ClosedRange<Int> {
        minutes(AlertSettings.predictionLeadRange.lowerBound)...minutes(AlertSettings.predictionLeadRange.upperBound)
    }

    private func minutes(_ interval: TimeInterval) -> Int {
        Int(interval / 60)
    }

    private func minutesBinding(_ keyPath: WritableKeyPath<AlertSettings, TimeInterval>) -> Binding<Int> {
        Binding(
            get: { minutes(settings[keyPath: keyPath]) },
            set: { settings[keyPath: keyPath] = TimeInterval($0 * 60) }
        )
    }

    /// Set back to the low threshold, it follows that threshold again.
    private var predictedLowThreshold: Binding<Double> {
        Binding(
            get: { settings.predictedLowThreshold ?? lowThreshold },
            set: { value in
                let rounded = (value * 10).rounded() / 10
                settings.predictedLowThreshold = abs(rounded - lowThreshold) < 0.05 ? nil : rounded
            }
        )
    }

    private func levelBinding(_ level: AlertLevel) -> Binding<Bool> {
        Binding(
            get: { settings.enabledLevels.contains(level) },
            set: { isOn in
                if isOn {
                    settings.enabledLevels.insert(level)
                } else {
                    settings.enabledLevels.remove(level)
                }
            }
        )
    }
}
