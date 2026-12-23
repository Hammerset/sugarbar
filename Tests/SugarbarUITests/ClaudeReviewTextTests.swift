import Foundation
import Testing

import SugarbarCore
@testable import SugarbarUI

@Suite struct ClaudeReviewTextTests {
    private func forecast(_ values: [Double]) -> Forecast {
        Forecast(
            points: values.enumerated().map { ForecastPoint(date: Date(timeIntervalSince1970: Double($0.offset) * 300), value: $0.element) },
            insulinOnBoard: 0, carbsOnBoard: 0, lowCrossing: nil, highCrossing: nil
        )
    }

    private func line(_ standard: [Double], _ reviewed: [Double]) -> String {
        claudeReviewLowLine(standard: forecast(standard), reviewed: forecast(reviewed), threshold: 3.9) { "\(Int($0.timeIntervalSince1970 / 60)) min" }
    }

    @Test func aLowInEitherCurveIsAlwaysSaid() {
        #expect(line([6, 5, 4.5], [6, 5, 5]).hasPrefix("Neither"))
        #expect(line([6, 4, 3.5], [6, 5, 5]).contains("default forecast goes low at 10 min"))
        #expect(line([6, 5, 5], [6, 3.8, 3]).contains("will not warn"))
        #expect(line([6, 4, 3.5], [6, 3.8, 3]) == "Low at 10 min in the default forecast, 5 min in the reviewed one.")
        #expect(line([3.5, 4, 5], [3.5, 4, 5]).hasPrefix("Glucose is low now"))
    }

    @Test func aFailureNamesItsCause() {
        #expect(claudeReviewFailure(SyncError.server(status: 503, message: "Claude is busy.")) == "Claude is busy.")
        #expect(claudeReviewFailure(URLError(.timedOut)).contains("in time"))
        #expect(claudeReviewFailure(URLError(.notConnectedToInternet)).contains("could not be reached"))
    }
}
