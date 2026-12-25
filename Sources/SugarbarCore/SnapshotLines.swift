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

func doseSource(_ dose: InsulinDose) -> String {
    let source = dose.isManual ? "entered in sugarbar, pen not yet synced" : dose.isScanned ? "pen, scanned in sugarbar\(dose.pen?.awaitsAnswer == true ? ", may be a priming shot, not checked by the user" : "")" : dose.isFromPen ? "pen" : "typed into Glooko"
    if let name = dose.insulinName, !name.isEmpty { return " (\(name), \(source))" }
    return " (\(source))"
}

func mealLabel(_ meal: Meal) -> String {
    let summary = meal.summary
        .components(separatedBy: .newlines)
        .joined(separator: " ")
        .replacingOccurrences(of: "\"", with: "'")
        .trimmingCharacters(in: .whitespaces)
    guard !summary.isEmpty else { return "" }
    return " \"\(summary.count > 60 ? String(summary.prefix(57)) + "..." : summary)\""
}

func macroDetail(_ meal: Meal) -> String {
    var parts: [String] = []
    if let estimate = meal.estimatedCarbsGrams, formatGrams(estimate) != formatGrams(meal.carbsGrams) {
        parts.append("Claude estimated \(formatGrams(estimate)) g carbs")
    }
    if let macros = macroLine(fat: meal.fatGrams, protein: meal.proteinGrams, energy: meal.energyKcal, absorption: meal.absorption, fibre: meal.fibreGrams) {
        parts.append(macros)
    }
    if meal.carbAbsorption != .normal {
        parts.append("logged as \(meal.carbAbsorption.label.lowercased()) absorption")
    }
    if let foods = meal.foods, !foods.isEmpty { parts.append("foods: " + mealFoodsLine(foods)) }
    return parts.isEmpty ? "" : " (" + parts.joined(separator: "; ") + ")"
}
