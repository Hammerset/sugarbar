import SwiftUI
import SugarbarCore

public enum ClaudeReviewState: Equatable, Sendable {
    case none
    case asking
    case shown(ClaudeReview, Forecast)
    /// Why there is no review; the default Forecast stands.
    case failed(String)
}

func claudeReviewFailure(_ error: Error) -> String {
    switch error {
    case let SyncError.server(_, message?): message
    case let error as SyncError: error.localizedDescription
    case let error as URLError where error.code == .timedOut: "Claude did not answer in time."
    default: "The Sync Server could not be reached."
    }
}

/// What the two curves say about lows, and that only the default one drives anything. Like the Early Warnings,
/// it leaves out carbs that are only planned.
func claudeReviewLowLine(standard: Forecast, reviewed: Forecast, threshold: Double, format: (Date) -> String) -> String {
    func low(_ forecast: Forecast) -> Date? {
        let points = forecast.withoutUpcomingPlans?.points ?? forecast.points
        guard let start = points.first?.date else { return nil }
        return points.first { $0.value < threshold && $0.date.timeIntervalSince(start) <= forecastDisplayHorizon }?.date
    }
    if let now = standard.points.first?.value, now < threshold { return "Glucose is low now. Neither curve changes what to do about that." }
    switch (low(standard), low(reviewed)) {
    case (nil, nil): return "Neither curve goes low in the next 3 hours."
    case let (standard?, nil): return "The default forecast goes low at \(format(standard)); the reviewed one does not. Alerts follow the default."
    case let (nil, reviewed?): return "The reviewed forecast goes low at \(format(reviewed)); the default one does not. Alerts follow the default, so they will not warn of it."
    case let (standard?, reviewed?): return "Low at \(format(standard)) in the default forecast, \(format(reviewed)) in the reviewed one."
    }
}

/// The button that asks Claude, and what it answered. Hidden unless the Sync Server can ask.
public struct ClaudeReviewSection: View {
    private let model: GlucoseModel
    @AppStorage("claudeReview.explained") private var wasExplained = false
    @State private var isExplaining = false

    public init(model: GlucoseModel) { self.model = model }

    public var body: some View {
        if model.claudeReviewIsAvailable, model.forecast != nil || model.claudeReview != .none {
            VStack(alignment: .leading, spacing: 8) {
                switch model.claudeReview {
                case .none:
                    if isExplaining { explanation } else { askButton("Ask Claude to Review Forecast") }
                case .asking:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Claude is looking at the forecast. This can take a minute.").foregroundStyle(.secondary)
                    }
                case let .shown(review, reviewed):
                    shown(review, reviewed)
                case let .failed(reason):
                    Text("No review: \(reason) The default forecast stands.").foregroundStyle(.secondary)
                    if isExplaining { explanation } else { askButton("Ask Again") }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func askButton(_ title: String) -> some View {
        Button(title, systemImage: "sparkles") {
            if wasExplained { ask() } else { isExplaining = true }
        }
        .disabled(model.claudeReviewObstacle != nil)
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("This sends data to Anthropic through your Sync Server each time you ask: the last 3 hours of glucose, recent insulin and meals, your therapy settings, and the foods and notes that matter now. Your name and account are not sent.")
            Text("Claude can suggest a different meal speed or insulin effect for this forecast only. Your settings, meals, suggested dose and alerts do not change.")
            HStack {
                Button("Send and Review") {
                    wasExplained = true
                    isExplaining = false
                    ask()
                }
                Button("Cancel") { isExplaining = false }
            }
        }
    }

    @ViewBuilder
    private func shown(_ review: ClaudeReview, _ reviewed: Forecast) -> some View {
        HStack {
            Label("Claude's Review", systemImage: "sparkles").font(.body.weight(.semibold))
            Spacer()
            Text(review.askedAt, format: .dateTime.hour().minute()).foregroundStyle(.secondary)
        }
        Text(review.summary)
        if review.changesNothing {
            Text("No change to the forecast.").foregroundStyle(.secondary)
        } else {
            HStack(spacing: 12) {
                legend("Default", tint: .primary.opacity(0.7), dash: [4, 4])
                legend("Reviewed", tint: claudeReviewTint, dash: [1, 4])
            }
            .foregroundStyle(.secondary)
            if let insulin = review.insulinEffect {
                change("Insulin acts at \(Int((insulin.factor * 100).rounded()))% of your setting", insulin.reason, insulin.evidence)
            }
            ForEach(review.mealChanges) { meal in
                change("\(meal.name): \(meal.from.label.lowercased()) → \(meal.to.label.lowercased()) absorption", meal.reason, meal.evidence)
            }
            if let forecast = model.forecast {
                Text(claudeReviewLowLine(standard: forecast, reviewed: reviewed, threshold: model.thresholds.low) { $0.formatted(date: .omitted, time: .shortened) })
            }
        }
        Text("An AI estimate, not medical advice. It does not change your suggested dose, and goes away after 30 minutes or when insulin, meals or settings change.")
            .foregroundStyle(.secondary)
        if let score = model.claudeReviewScore {
            Text("Over \(score.count) earlier \(score.count == 1 ? "review" : "reviews"), an hour ahead: default off by \(formatOneDecimal(score.standardError)), reviewed by \(formatOneDecimal(score.reviewedError)) mmol/L on average.")
                .foregroundStyle(.secondary)
        }
        Button("Remove Review") { model.dismissClaudeReview() }
    }

    private func change(_ title: String, _ reason: String, _ evidence: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.semibold)
            Text(reason)
            if !evidence.isEmpty { Text("Based on: \(evidence)").foregroundStyle(.secondary) }
        }
    }

    private func legend(_ name: String, tint: Color, dash: [CGFloat]) -> some View {
        HStack(spacing: 4) {
            Path { path in
                path.move(to: CGPoint(x: 1, y: 4))
                path.addLine(to: CGPoint(x: 23, y: 4))
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dash))
            .frame(width: 24, height: 8)
            .accessibilityHidden(true)
            Text(name)
        }
    }

    private func ask() {
        Task { await model.askClaudeForReview() }
    }
}
