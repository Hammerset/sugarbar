import Foundation

public struct GlookoDashboard: Equatable, Sendable {
    public let patientId: String
    public let apiBase: URL
}

public func parseCSRFToken(fromLoginPage html: String) -> String? {
    firstCapture(#"name="csrf-token" content="([^"]+)""#, in: html)
}

/// The dashboard's inline bootstrap script carries the patient id and the regional
/// API host; both are absent when sign-in bounced back to the login form.
public func parseDashboard(_ html: String) -> GlookoDashboard? {
    guard
        let patientId = firstCapture(#"window\.patient\s*=\s*"([^"]+)""#, in: html),
        let apiString = firstCapture(#"apiUrl:\s*'([^']+)'"#, in: html),
        let apiBase = URL(string: apiString)
    else { return nil }
    return GlookoDashboard(patientId: patientId, apiBase: apiBase)
}

private func firstCapture(_ pattern: String, in text: String) -> String? {
    guard
        let regex = try? NSRegularExpression(pattern: pattern),
        let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
        let range = Range(match.range(at: 1), in: text)
    else { return nil }
    return String(text[range])
}

public let glookoCGMSeries = ["cgmLow", "cgmNormal", "cgmHigh"]
public let glookoInsulinSeries = ["gkInsulinBolus", "gkInsulinBasal"]

public struct GlookoHistory: Equatable, Sendable {
    public let readings: [Reading]
    public let doses: [InsulinDose]
    /// Both insulin series came back and every entry decoded, so a Dose missing here is gone from Glooko.
    public let hasEveryDose: Bool
}

private struct GraphDataEnvelope: Decodable {
    let series: Series?

    struct Series: Decodable {
        let gkInsulinBolus: [Entry]?
        let gkInsulinBasal: [Entry]?
        let cgmLow: [Entry]?
        let cgmNormal: [Entry]?
        let cgmHigh: [Entry]?
    }

    struct Entry: Decodable {
        let name: String?
        let timestamp: String?
        let value: Double?
        let deviceName: String?
        let calculated: Bool?

        func dose(kind: InsulinKind, wallClock: GlookoWallClock) -> InsulinDose? {
            guard let units = value, let timestamp = timestamp.flatMap(wallClock.parse) else { return nil }
            return InsulinDose(kind: kind, units: units, timestamp: timestamp, insulinName: name, deviceName: deviceName)
        }

        /// Glooko has no Trend for CGM points, and skips its own interpolated ("calculated") ones.
        func reading(wallClock: GlookoWallClock) -> Reading? {
            guard calculated != true, let value, let timestamp = timestamp.flatMap(wallClock.parse) else { return nil }
            return Reading(value: mmolPerL(fromMgPerDl: glookoMgPerDl(value)), timestamp: timestamp, trend: .notDetermined)
        }
    }
}

/// CGM values are mg/dL x 100, with sentinels for the sensor's LO and HI clamps.
func glookoMgPerDl(_ value: Double) -> Double {
    switch value {
    case 200_100: 500
    case 100: 40
    default: value / 100
    }
}

public func decodeGlookoHistory(_ data: Data, timeZone: TimeZone) throws -> GlookoHistory {
    let wallClock = GlookoWallClock(timeZone: timeZone)
    let series = try JSONDecoder().decode(GraphDataEnvelope.self, from: data).series
    let bolusEntries = series?.gkInsulinBolus ?? []
    let basalEntries = series?.gkInsulinBasal ?? []
    let boluses = bolusEntries.compactMap { $0.dose(kind: .bolus, wallClock: wallClock) }
    let basals = basalEntries.compactMap { $0.dose(kind: .basal, wallClock: wallClock) }
    let cgm = (series?.cgmLow ?? []) + (series?.cgmNormal ?? []) + (series?.cgmHigh ?? [])
    return GlookoHistory(
        readings: cgm.compactMap { $0.reading(wallClock: wallClock) }.sorted { $0.timestamp < $1.timestamp },
        doses: numberingSameTimeDoses(boluses + basals),
        hasEveryDose: series?.gkInsulinBolus != nil && series?.gkInsulinBasal != nil
            && boluses.count == bolusEntries.count && basals.count == basalEntries.count
    )
}

public func formURLEncoded(_ fields: [(String, String)]) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._*")
    return fields.map { name, value in
        let encode = { (s: String) in
            s.addingPercentEncoding(withAllowedCharacters: allowed)!.replacingOccurrences(of: "%20", with: "+")
        }
        return "\(encode(name))=\(encode(value))"
    }.joined(separator: "&")
}
