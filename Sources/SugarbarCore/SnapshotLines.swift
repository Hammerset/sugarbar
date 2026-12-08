import Foundation

/// A run of Readings below the low threshold, merged across gaps of up to 15 minutes.
struct LowEpisode: Equatable {
    let start: Date
    let end: Date
    let nadir: Reading
}

func lowEpisodes(_ readings: [Reading], below low: Double) -> [LowEpisode] {
    var episodes: [LowEpisode] = []
    var current: (start: Date, end: Date, nadir: Reading)?
    for reading in readings where reading.value < low {
        if let open = current, reading.timestamp.timeIntervalSince(open.end) <= 15 * 60 {
            current = (open.start, reading.timestamp, reading.value < open.nadir.value ? reading : open.nadir)
        } else {
            if let open = current { episodes.append(LowEpisode(start: open.start, end: open.end, nadir: open.nadir)) }
            current = (reading.timestamp, reading.timestamp, reading)
        }
    }
    if let open = current { episodes.append(LowEpisode(start: open.start, end: open.end, nadir: open.nadir)) }
    return episodes
}

/// The sensor's own arrow next to the rate computed from the Readings (mmol/L per minute), flagged when they disagree.
public func trendText(sensor: Trend, rate: Double?) -> String {
    var text = sensor == .notDetermined
        ? "no sensor arrow"
        : "sensor arrow " + [sensor.arrowText, sensor.label].compactMap(\.self).joined(separator: " ")
    guard let rate else { return text }
    text += ", computed \(String(format: "%+.2f", (rate * 100).rounded() / 100 + 0)) mmol/L per min"
    if trendDisagrees(rate: rate, sensor: sensor) { text += " (they disagree: treat the trend as uncertain)" }
    return text
}

/// Nil when there are none. `format` renders a time with the given pattern.
public func sensorArtifactLine(_ artifacts: [SensorArtifact], format: (Date, String) -> String) -> String? {
    guard !artifacts.isEmpty else { return nil }
    return "Likely sensor artifacts (night-time compression lows: a sharp dip and quick recovery with no carbs logged), left out of the figures above: "
        + artifacts.map {
            "\(format($0.start, "EEE HH:mm"))–\(format($0.end, "HH:mm")) lowest \(formatMmolPerL($0.lowest.value)) at \(format($0.lowest.timestamp, "HH:mm"))"
        }.joined(separator: "; ") + "."
}

func doseSource(_ dose: InsulinDose) -> String {
    let source = dose.isManual ? "entered in sugarbar, pen not yet synced" : dose.isFromPen ? "pen" : "typed into Glooko"
    if let name = dose.insulinName, !name.isEmpty { return " (\(name), \(source))" }
    return " (\(source))"
}

func mealLabel(_ meal: Meal) -> String {
    let summary = meal.summary
        .components(separatedBy: .newlines)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespaces)
    guard !summary.isEmpty else { return "" }
    return " \"\(summary.count > 60 ? String(summary.prefix(57)) + "..." : summary)\""
}

func macroDetail(_ meal: Meal) -> String {
    var parts: [String] = []
    if let estimate = meal.estimatedCarbsGrams, formatGrams(estimate) != formatGrams(meal.carbsGrams) {
        parts.append("Claude estimated \(formatGrams(estimate)) g carbs")
    }
    if let macros = macroLine(fat: meal.fatGrams, protein: meal.proteinGrams, energy: meal.energyKcal, absorption: meal.absorption) {
        parts.append(macros)
    }
    if meal.carbAbsorption != .normal {
        parts.append("logged as \(meal.carbAbsorption.label.lowercased()) absorption")
    }
    return parts.isEmpty ? "" : " (" + parts.joined(separator: "; ") + ")"
}
