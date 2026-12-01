import Foundation

/// Glooko's timestamps (and query dates) are the patient's wall-clock time with a literal "Z", not
/// UTC: "22:20:49.000Z" means 22:20 local. The offset is the one in force at that moment, so
/// entries either side of a DST change keep their own local time.
public struct GlookoWallClock: Sendable {
    public let timeZone: TimeZone

    public init(timeZone: TimeZone) {
        self.timeZone = timeZone
    }

    private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let wholeSeconds = Date.ISO8601FormatStyle()

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    public func format(_ date: Date) -> String {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
        let whole = Date(timeIntervalSince1970: (milliseconds / 1000).rounded(.down))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: whole)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!,
            Int(milliseconds - whole.timeIntervalSince1970 * 1000)
        )
    }

    /// An hour repeated when DST ends reads as its first pass.
    public func parse(_ text: String) -> Date? {
        guard let reading = (try? Self.withFraction.parse(text)) ?? (try? Self.wholeSeconds.parse(text)) else { return nil }
        let wholeReading = Date(timeIntervalSince1970: reading.timeIntervalSince1970.rounded(.down))
        let parts = Self.utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: wholeReading)
        guard let whole = calendar.date(from: parts) else { return nil }
        // Shifted by whole seconds, so a Dose keeps the exact time (and id) it was stored with.
        return reading.addingTimeInterval(whole.timeIntervalSince(wholeReading))
    }

    public func clockTime(_ date: Date) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour!, parts.minute!)
    }
}

/// Every device and the Sync Server must read Glooko's wall-clock times in the same zone, or the
/// same Dose gets a different time and id on each. Kept with the History it describes.
public struct GlookoZones: Codable, Equatable, Sendable {
    /// The zone the Sync Server's Glooko bridge uses, from its synced settings.
    public var bridge: String?
    /// The device's zone when it first read Glooko; stays put when the device travels.
    public var home: String?
    /// The zone the stored Glooko Doses were last read in.
    public var applied: String?

    public init(bridge: String? = nil, home: String? = nil, applied: String? = nil) {
        self.bridge = bridge
        self.home = home
        self.applied = applied
    }

    var timeZone: TimeZone? {
        [bridge, home].lazy.compactMap { $0.flatMap(TimeZone.init(identifier:)) }.first
    }
}

public extension HistoryStore {
    /// The bridge's zone when it is known, else the home zone, captured from `current` the first time.
    func glookoTimeZone(current: TimeZone = .current) -> TimeZone {
        if let zone = glookoZones().timeZone { return zone }
        return updateGlookoZones { $0.home = current.identifier }.timeZone ?? current
    }
}
