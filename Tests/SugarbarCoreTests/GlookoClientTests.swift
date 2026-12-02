import Foundation
import Testing

@testable import SugarbarCore

private let loginPageHTML = #"<html><head><meta name="csrf-token" content="tok-1" /></head><body></body></html>"#
private let dashboardHTML = """
<html><body><script>
  window.patient = "eu-west-1-patient-42";
  window.glookoConfig = { apiUrl: 'https://eu.api.glooko.com', other: 1 };
</script></body></html>
"""
private let dosesJSON = """
{
  "series": {
    "cgmDeviceDataBrand": "FreeStyle",
    "gkInsulinBolus": [
      { "name": "Novorapid®", "units": "units", "timestamp": "2026-10-12T17:14:02.000Z", "x": 1791825242,
        "y": 4.0, "delivered": true, "value": 4.0, "group": "gkInsulin",
        "deviceName": "Novo Nordisk NovoPen® 6/Echo Plus" }
    ],
    "gkInsulinBasal": [
      { "name": "Tresiba", "units": "units", "timestamp": "2026-10-12T08:35:00.000Z", "x": 1791794100,
        "y": 9.0, "delivered": false, "value": 9.0, "group": "gkInsulin", "deviceName": null }
    ],
    "cgmNormal": [
      { "timestamp": "2026-10-12T17:09:47.000Z", "x": 1791824987, "y": 8.0, "value": 14400, "calculated": false, "mealTag": "none" },
      { "timestamp": "2026-10-12T17:14:47.000Z", "x": 1791825287, "y": 8.2, "value": 14800, "calculated": true, "mealTag": "none" }
    ],
    "cgmHigh": [
      { "timestamp": "2026-10-12T17:04:47.000Z", "x": 1791824687, "y": 27.8, "value": 200100, "calculated": false, "mealTag": "none" }
    ],
    "cgmLow": []
  },
  "devices": ["NOVO_NOVOPEN"]
}
"""

private let oslo = TimeZone(identifier: "Europe/Oslo")!

@Suite struct GlookoDecodingTests {
    @Test func decodesPenBolusAndManualBasalAsWallClockTime() throws {
        let doses = try decodeGlookoHistory(Data(dosesJSON.utf8), timeZone: oslo).doses

        #expect(doses.count == 2)
        #expect(doses[0].kind == .basal)
        #expect(doses[0].units == 9)
        #expect(doses[0].insulinName == "Tresiba")
        #expect(!doses[0].isFromPen)
        // "08:35:00.000Z" is 08:35 Oslo time (UTC+2 in October), i.e. 06:35Z.
        #expect(doses[0].timestamp == Date(timeIntervalSince1970: 1_791_794_100 - 7200))

        #expect(doses[1].kind == .bolus)
        #expect(doses[1].units == 4)
        #expect(doses[1].deviceName == "Novo Nordisk NovoPen® 6/Echo Plus")
        #expect(doses[1].isFromPen)
        #expect(doses[1].timestamp == Date(timeIntervalSince1970: 1_791_825_242 - 7200))
    }

    @Test func decodesCGMReadingsFromHundredthsOfMgPerDlWithoutTrend() throws {
        let readings = try decodeGlookoHistory(Data(dosesJSON.utf8), timeZone: oslo).readings

        // The interpolated ("calculated") point is dropped; 200100 is Glooko's HI sentinel.
        #expect(readings.count == 2)
        #expect(readings[0].outOfRange == .high)
        #expect(readings[0].timestamp == Date(timeIntervalSince1970: 1_791_824_687 - 7200))
        #expect(abs(readings[1].value - mmolPerL(fromMgPerDl: 144)) < 0.0001)
        #expect(readings.allSatisfy { $0.trend == .notDetermined })
    }

    @Test func toleratesMissingSeries() throws {
        let history = try decodeGlookoHistory(Data(#"{ "series": {} }"#.utf8), timeZone: oslo)
        #expect(history.doses.isEmpty && history.readings.isEmpty)
    }

    @Test func parsesDashboardBootstrap() {
        let dashboard = parseDashboard(dashboardHTML)
        #expect(dashboard?.patientId == "eu-west-1-patient-42")
        #expect(dashboard?.apiBase == URL(string: "https://eu.api.glooko.com"))
        #expect(parseDashboard(loginPageHTML) == nil)
    }

    @Test func formEncodesReservedCharacters() {
        #expect(formURLEncoded([("user[email]", "a+b@c.no"), ("pw", "x y&z")]) == "user%5Bemail%5D=a%2Bb%40c.no&pw=x+y%26z")
    }
}

@Suite struct InsulinDoseTests {
    @Test func totalsAndFindsNearbyDoses() {
        let now = Date(timeIntervalSince1970: 1_791_800_000)
        let doses = [
            InsulinDose(kind: .basal, units: 10, timestamp: now.addingTimeInterval(-5 * 3600), insulinName: nil, deviceName: nil),
            InsulinDose(kind: .bolus, units: 4, timestamp: now.addingTimeInterval(-3 * 3600), insulinName: nil, deviceName: "pen"),
            InsulinDose(kind: .bolus, units: 1.5, timestamp: now.addingTimeInterval(-600), insulinName: nil, deviceName: "pen"),
        ]
        #expect(insulinTotals(doses) == InsulinTotals(bolus: 5.5, basal: 10))
        #expect(insulinDoses(near: now.addingTimeInterval(-500), in: doses, tolerance: 300).map(\.units) == [1.5])
        #expect(insulinDoses(near: now.addingTimeInterval(-1000), in: doses, tolerance: 300).isEmpty)
        #expect(formatUnits(1.5) == "1.5")
        #expect(formatUnits(10) == "10")
    }
}
