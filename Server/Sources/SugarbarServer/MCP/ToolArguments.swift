import Foundation

struct ToolArguments: Sendable {
    let values: [String: JSONValue]

    init(_ values: [String: JSONValue]) { self.values = values }

    func string(_ name: String) throws -> String? {
        guard let value = values[name], value != .null else { return nil }
        guard let text = value.stringValue else { throw ToolError("\(name) must be a string") }
        return text
    }

    func number(_ name: String) throws -> Double? {
        guard let value = values[name], value != .null else { return nil }
        if let number = value.doubleValue, number.isFinite { return number }
        if let text = value.stringValue, let number = Double(text), number.isFinite { return number }
        throw ToolError("\(name) must be a number")
    }

    func strings(_ name: String) throws -> [String]? {
        guard let value = values[name], value != .null else { return nil }
        guard case .array(let items) = value else { throw ToolError("\(name) must be a list of strings") }
        return try items.map {
            guard let text = $0.stringValue else { throw ToolError("\(name) must be a list of strings") }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func objects(_ name: String) throws -> [ToolArguments]? {
        guard let value = values[name], value != .null else { return nil }
        guard case .array(let items) = value else { throw ToolError("\(name) must be a list") }
        return try items.map {
            guard let fields = $0.objectValue else { throw ToolError("\(name) must be a list of objects") }
            return ToolArguments(fields)
        }
    }

    func uuid(_ name: String) throws -> UUID? {
        guard let text = try string(name) else { return nil }
        guard let id = UUID(uuidString: text.trimmingCharacters(in: .whitespaces)) else { throw ToolError("\(name) is not a valid id") }
        return id
    }

    func bool(_ name: String) throws -> Bool? {
        guard let value = values[name], value != .null else { return nil }
        guard case .bool(let flag) = value else { throw ToolError("\(name) must be true or false") }
        return flag
    }

    func choice(_ name: String, _ allowed: [String]) throws -> String? {
        guard let text = try string(name) else { return nil }
        let lowered = text.lowercased()
        guard allowed.contains(lowered) else { throw ToolError("\(name) must be one of \(allowed.joined(separator: ", "))") }
        return lowered
    }

    func date(_ name: String, in clock: LocalClock) throws -> Date? {
        guard let text = try string(name) else { return nil }
        guard let date = clock.parse(text) else {
            throw ToolError("\(name) must be ISO 8601, e.g. 2026-12-01T08:30, 2026-12-01T08:30+01:00 or 2026-12-01")
        }
        return date
    }

    func timeZone(fallback: String?) throws -> TimeZone {
        if let name = try string("time_zone") {
            guard let zone = TimeZone(identifier: name) else { throw ToolError("time_zone \(name) is not an IANA time zone") }
            return zone
        }
        return fallback.flatMap(TimeZone.init(identifier:)) ?? .current
    }

    /// `from`/`to`, else the `hours` (or `defaultHours`) before `to`. A date-only `to` covers that whole local day.
    func range(in clock: LocalClock, now: Date, defaultHours: Double, maximumDays: Double = 90) throws -> ClosedRange<Date> {
        var to = try date("to", in: clock) ?? now
        if let text = try string("to"), let day = clock.parseDay(text) { to = clock.dayAfter(day) }
        let from: Date
        if let start = try date("from", in: clock) {
            from = start
        } else {
            let hours = try number("hours") ?? defaultHours
            guard hours > 0 else { throw ToolError("hours must be positive") }
            from = to.addingTimeInterval(-hours * 3600)
        }
        guard from < to else { throw ToolError("from must be before to") }
        guard to.timeIntervalSince(from) <= maximumDays * 86400 else { throw ToolError("the range can be at most \(Int(maximumDays)) days") }
        return from...to
    }
}

/// Reads and writes times in the user's time zone.
struct LocalClock: Sendable {
    let timeZone: TimeZone

    private static let zonedPatterns = ["yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mmXXXXX"]
    private static let localPatterns = ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"]

    func parse(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for pattern in Self.zonedPatterns + Self.localPatterns {
            if let date = formatter(pattern).date(from: trimmed) { return date }
        }
        return nil
    }

    /// The local midnight a date-only text names.
    func parseDay(_ text: String) -> Date? {
        formatter("yyyy-MM-dd").date(from: text.trimmingCharacters(in: .whitespaces))
    }

    func dayAfter(_ midnight: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(byAdding: .day, value: 1, to: midnight) ?? midnight.addingTimeInterval(86400)
    }

    func format(_ date: Date, _ pattern: String = "yyyy-MM-dd HH:mm") -> String {
        formatter(pattern).string(from: date)
    }

    func iso(_ date: Date) -> String { format(date, "yyyy-MM-dd'T'HH:mmXXXXX") }

    /// "Europe/Oslo (UTC+01:00)"
    func zoneLabel(at date: Date) -> String {
        let offset = timeZone.secondsFromGMT(for: date)
        return String(format: "%@ (UTC%@%02d:%02d)", timeZone.identifier, offset < 0 ? "-" : "+", abs(offset) / 3600, abs(offset) % 3600 / 60)
    }

    func rangeLabel(_ range: ClosedRange<Date>) -> String {
        "\(format(range.lowerBound)) – \(format(range.upperBound)) \(zoneLabel(at: range.upperBound))"
    }

    func day(_ date: Date) -> String { format(date, "EEE yyyy-MM-dd") }

    private func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        formatter.isLenient = false
        return formatter
    }
}
