import Foundation
import SugarbarCore

enum MCPTools {
    static let all: [MCPTool] = [summary, glucose, doses, meals, stateAt, learnedTherapy] + PersonalTools.all + WriteTools.all

    static let timeZoneProperty: [String: JSONValue] = [
        "time_zone": Schema.string("IANA time zone for reading and showing times. Defaults to the one the apps set (Glooko settings), else the server's."),
    ]

    static func rangeProperties(defaultHours: Int) -> [String: JSONValue] {
        timeZoneProperty.merging([
            "from": Schema.string("Start, ISO 8601 (2026-12-01T06:00, with or without offset) or a date (its start). Defaults to `hours` before `to`."),
            "to": Schema.string("End, ISO 8601 or a date; a date alone means the end of that day. Defaults to now."),
            "hours": Schema.number("Length of the range when `from` is not given. Default \(defaultHours)."),
        ]) { $1 }
    }

    static func context(_ tool: ToolContext, _ arguments: ToolArguments) async throws -> (LocalClock, GlookoView) {
        let glooko = try await tool.data.glooko()
        return (LocalClock(timeZone: try arguments.timeZone(fallback: glooko.settings?.timeZone)), glooko)
    }

    static let summary = MCPTool(
        name: "summary",
        title: "Snapshot for dose estimation",
        description: """
        The app's "Copy for Claude" snapshot, computed from synced data: glucose now with trend and rate, glucose over the window, \
        every Dose and Meal, the foods in them with how glucose went after them before, illness and other noted context, \
        Insulin and Carbs on Board, the Forecast, Therapy Settings and learned suggestions the user has not accepted. \
        Start here when helping estimate a bolus.
        """,
        properties: timeZoneProperty.merging([
            "hours": Schema.number("How far back to look: 4, 12, 24, 72, 168, 336, 720 or 2160 (rounded up to the next). Default 24."),
        ]) { $1 }
    ) { tool, arguments in
        let (clock, glooko) = try await context(tool, arguments)
        let hours = try arguments.number("hours") ?? 24
        let window = HistoryWindow.allCases.first { Double($0.hours) >= hours } ?? .ninetyDays
        let now = tool.now
        let settings = try await tool.data.settings()
        let lookback = max(window.duration, ForecastLearningOptions.default.lookback + 86400)
        let history = try await tool.data.history(in: now.addingTimeInterval(-lookback)...now, glooko: glooko)
        let meals = try await tool.data.meals(in: now.addingTimeInterval(-lookback)...now.addingTimeInterval(86400))
        let view = window.interval(endingAt: now)
        let foods = try await tool.data.foods()
        let notes = try await tool.data.contextNotes()
        let forecast = forecastFromHistory(history, meals: meals, sensorActivation: nil, settings: settings, now: now)
        let estimate = estimateTherapy(history: history, meals: meals, settings: settings, now: now)
        let learning = learnForecastParameters(history: history, meals: meals, settings: settings, now: now)
        let inView = Set(meals.filter { $0.timestamp >= view.lowerBound }.flatMap { $0.foods ?? [] }.map(\.foodId))
        let foodLearning = try await tool.data.foodLearning(
            foods.filter { inView.contains($0.id) }, notes: notes, settings: settings, glooko: glooko, now: now, timeZone: clock.timeZone
        )
        return claudeSnapshot(
            readings: history.readings(in: view),
            doses: history.doses(in: view),
            meals: meals,
            latest: history.readings(in: now.addingTimeInterval(-3600)...now).last,
            sensorActivation: nil,
            forecast: forecast,
            forecastReview: nil,
            settings: settings,
            foods: foods,
            foodLearning: foodLearning,
            notes: notes,
            suggestions: settings.visibleSuggestions(estimate, forecastLearning: learning),
            window: window,
            now: now,
            timeZone: clock.timeZone
        )
    }

    static let glucose = MCPTool(
        name: "get_glucose",
        title: "Glucose readings",
        description: """
        CGM glucose (mmol/L) over a time range: mean, lowest, highest, time in range, then values averaged per slot. \
        Slots default to 5 min up to 12 h, 15 min up to 3 days, else 60 min; resolution_minutes 0 lists every Reading.
        """,
        properties: rangeProperties(defaultHours: 6).merging([
            "resolution_minutes": Schema.number("Minutes per averaged slot; 0 lists every Reading."),
        ]) { $1 }
    ) { tool, arguments in
        let (clock, _) = try await context(tool, arguments)
        let range = try arguments.range(in: clock, now: tool.now, defaultHours: 6)
        let thresholds = try await tool.data.settings().thresholds
        let readings = try await tool.data.readings(in: range)
        guard let latest = readings.last else { return "No glucose Readings \(clock.rangeLabel(range))." }
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        let requested = try arguments.number("resolution_minutes") ?? (span <= 12 * 3600 ? 5 : span <= 3 * 86400 ? 15 : 60)
        guard (0...1440).contains(requested) else { throw ToolError("resolution_minutes must be between 0 and 1440") }
        let resolution = Int(requested)

        var lines = ["Glucose in mmol/L, \(clock.rangeLabel(range)): \(readings.count) Readings."]
        lines.append(statsLine(readings, thresholds: thresholds, clock: clock))
        lines.append("Last Reading \(formatMmolPerL(latest.value))\(latest.trend.arrowText.map { " \($0)" } ?? "") \(latest.trend.label) at \(clock.format(latest.timestamp, "EEE HH:mm")).")
        func flagged(_ value: Double) -> String {
            formatMmolPerL(value) + (value < thresholds.low ? "L" : value > thresholds.high ? "H" : "")
        }
        lines.append("L = below \(formatMmolPerL(thresholds.low)), H = above \(formatMmolPerL(thresholds.high)).")
        var day = ""
        func dayHeader(_ date: Date) {
            let label = clock.day(date)
            if label != day { day = label; lines.append(label) }
        }
        if resolution == 0 {
            for reading in readings {
                dayHeader(reading.timestamp)
                lines.append("\(clock.format(reading.timestamp, "HH:mm")) \(flagged(reading.value))")
            }
        } else if resolution < 60, 60 % resolution == 0 {
            let columns = 60 / resolution
            lines.append("Mean per \(resolution) min, one row per hour, columns " + (0..<columns).map { String(format: ":%02d", $0 * resolution) }.joined(separator: " ") + "; - = no Reading.")
            let byHour = Dictionary(grouping: readings) { hourStart($0.timestamp, clock) }
            for hour in byHour.keys.sorted() {
                dayHeader(hour)
                let cells = (0..<columns).map { column -> String in
                    let start = hour.addingTimeInterval(Double(column * resolution * 60))
                    let values = byHour[hour]!.filter { $0.timestamp >= start && $0.timestamp < start.addingTimeInterval(Double(resolution * 60)) }.map(\.value)
                    return values.isEmpty ? "-" : flagged(values.reduce(0, +) / Double(values.count))
                }
                lines.append("\(clock.format(hour, "HH:mm"))  \(cells.joined(separator: " "))")
            }
        } else {
            lines.append("Mean (lowest–highest) per \(resolution) min.")
            let slot = Double(resolution * 60)
            let bySlot = Dictionary(grouping: readings) { floor($0.timestamp.timeIntervalSince1970 / slot) }
            for key in bySlot.keys.sorted() {
                let start = Date(timeIntervalSince1970: key * slot)
                let values = bySlot[key]!.map(\.value)
                dayHeader(start)
                lines.append("\(clock.format(start, "HH:mm"))  \(flagged(values.reduce(0, +) / Double(values.count))) (\(formatMmolPerL(values.min()!))–\(formatMmolPerL(values.max()!)))")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func hourStart(_ date: Date, _ clock: LocalClock) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = clock.timeZone
        return calendar.dateInterval(of: .hour, for: date)?.start ?? date
    }

    static func statsLine(_ readings: [SugarbarCore.Reading], thresholds: Thresholds, clock: LocalClock) -> String {
        let values = readings.map(\.value)
        let mean = values.reduce(0, +) / Double(values.count)
        let low = readings.min { $0.value < $1.value }!
        let high = readings.max { $0.value < $1.value }!
        var line = "Mean \(formatMmolPerL(mean)), lowest \(formatMmolPerL(low.value)) at \(clock.format(low.timestamp, "EEE HH:mm")), highest \(formatMmolPerL(high.value)) at \(clock.format(high.timestamp, "EEE HH:mm"))"
        if let tir = timeInRange(readings, thresholds: thresholds) {
            line += "; in range \(Int(tir.inRangePercent.rounded()))%, below \(Int(tir.lowPercent.rounded()))%, above \(Int((tir.percent(.high) + tir.percent(.urgentHigh)).rounded()))%"
        }
        return line + "."
    }

    static let doses = MCPTool(
        name: "get_doses",
        title: "Insulin doses",
        description: """
        Insulin Doses over a time range, oldest first: bolus or basal, units, insulin and source — `pen` (scanned in Sugarbar or synced \
        via Glooko), `glooko app` (typed into Glooko) or `manual` (entered in Sugarbar or here, with its id for delete_dose and its Glooko state). \
        A manual Dose whose pen Dose has arrived (same kind and units within 20 min) is listed as superseded and not counted. \
        Pen entries left out in the app (mostly priming shots: up to 2 u with another shot from the same pen within 2 minutes) are listed as such and not counted either. \
        Entries the app has asked the user about (priming or a Dose?) count until answered and are not in Glooko yet; say so when they matter.
        """,
        properties: rangeProperties(defaultHours: 24)
    ) { tool, arguments in
        let (clock, glooko) = try await context(tool, arguments)
        let range = try arguments.range(in: clock, now: tool.now, defaultHours: 24)
        let history = try await tool.data.history(in: range, glooko: glooko)
        let counted = history.doses(in: range)
        let countedIds = Set(counted.map(\.id))
        let all = history.allDoses().filter { range.contains($0.timestamp) && (countedIds.contains($0.id) || $0.isManual || $0.isLeftOut) }
        guard !all.isEmpty else { return "No insulin Doses \(clock.rangeLabel(range))." }
        var lines = ["Insulin Doses, \(clock.rangeLabel(range)):"]
        var day = ""
        for dose in all {
            let label = clock.day(dose.timestamp)
            if label != day { day = label; lines.append(label) }
            var line = "- \(clock.format(dose.timestamp, "HH:mm")) \(dose.kind.rawValue) \(formatUnits(dose.units)) u"
            if let name = dose.insulinName, !name.isEmpty { line += " \(name)" }
            if dose.isManual {
                line += " — manual, id \(dose.id)"
                if let state = glooko.state(of: dose) { line += ", Glooko: \(state.rawValue)" }
                if !countedIds.contains(dose.id) { line += "; superseded by its pen Dose, not counted" }
            } else if dose.isScanned {
                line += " — pen, scanned in Sugarbar"
                if dose.isLeftOut {
                    line += dose.pen?.isDecidedByUser == true ? "; left out by the user, not counted" : "; looks like a priming shot, not counted"
                } else if dose.pen?.awaitsAnswer == true {
                    line += "; counted, but may be a priming shot or a flushed cartridge: the user has not answered yet, and it is not sent to Glooko until then"
                } else if dose.pen?.needsCheck == true {
                    line += "; counted, but may be a priming shot or missing in Glooko, the user has not checked it"
                }
            } else {
                line += dose.isFromPen ? " — pen" : " — glooko app"
            }
            lines.append(line)
        }
        let totals = insulinTotals(counted)
        lines.append("Counted totals: bolus \(formatUnits(totals.bolus)) u, basal \(formatUnits(totals.basal)) u.")
        return lines.joined(separator: "\n")
    }

    static let meals = MCPTool(
        name: "get_meals",
        title: "Meals",
        description: """
        Meals over a time range, oldest first: id, time, carbs, fat, protein, energy, carb absorption speed, note, the foods it was made of, \
        whether eaten or planned (with the planned dose), and Glooko state.
        """,
        properties: rangeProperties(defaultHours: 24)
    ) { tool, arguments in
        let (clock, glooko) = try await context(tool, arguments)
        let range = try arguments.range(in: clock, now: tool.now, defaultHours: 24)
        let meals = try await tool.data.meals(in: range)
        guard !meals.isEmpty else { return "No Meals \(clock.rangeLabel(range))." }
        var lines = ["Meals, \(clock.rangeLabel(range)):"]
        var day = ""
        for meal in meals {
            let label = clock.day(meal.timestamp)
            if label != day { day = label; lines.append(label) }
            lines.append("- " + mealLine(meal, clock: clock, glooko: glooko))
        }
        lines.append("Eaten carbs: \(formatGrams(carbTotal(meals))) g.")
        return lines.joined(separator: "\n")
    }

    static func mealLine(_ meal: Meal, clock: LocalClock, glooko: GlookoView?) -> String {
        var parts = ["\(clock.format(meal.timestamp, "HH:mm")) \(formatGrams(meal.carbsGrams)) g carbs"]
        if !meal.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts[0] += " " + quotedText(meal.summary, limit: 1000) }
        if let macros = macroLine(fat: meal.fatGrams, protein: meal.proteinGrams, energy: meal.energyKcal, fibre: meal.fibreGrams) { parts.append(macros) }
        if let foods = meal.foods, !foods.isEmpty { parts.append("foods " + mealFoodsLine(foods)) }
        parts.append("absorption \(meal.carbAbsorption.rawValue)")
        parts.append(meal.state.rawValue)
        if let dose = meal.plan?.doseText { parts.append(dose) }
        parts.append("id \(meal.id.uuidString)")
        if let state = glooko?.state(of: meal) { parts.append("Glooko: \(state.rawValue)") }
        return parts.joined(separator: "; ")
    }

    static let stateAt = MCPTool(
        name: "get_state_at",
        title: "On board, forecast and settings at a time",
        description: """
        At a moment (default now): latest glucose, Insulin on Board (bolus only) and Carbs on Board, the app's Forecast from the \
        latest Reading (as it would have been made then), and the Therapy Settings in effect at that time.
        """,
        properties: timeZoneProperty.merging([
            "at": Schema.string("The moment, ISO 8601. Defaults to now."),
        ]) { $1 }
    ) { tool, arguments in
        let (clock, glooko) = try await context(tool, arguments)
        let at = try arguments.date("at", in: clock) ?? tool.now
        guard at <= tool.now.addingTimeInterval(60) else { throw ToolError("at must not be in the future") }
        var settings = try await tool.data.settings()
        let version = versionInEffect(settings.therapyLearning.versions, at: at)
        if let version { settings.therapy = version.therapy }
        let therapy = settings.therapy
        let lookback = max(therapy.insulinDuration, therapy.slowCarbAbsorptionTime)
        let history = try await tool.data.history(in: at.addingTimeInterval(-lookback)...at, glooko: glooko)
        let meals = try await tool.data.meals(in: at.addingTimeInterval(-lookback)...at)
        let forecast = forecastFromHistory(history, meals: meals, sensorActivation: nil, settings: settings, now: at)

        var lines = ["At \(clock.format(at, "EEE yyyy-MM-dd HH:mm")) \(clock.zoneLabel(at: at)):"]
        if let latest = history.readings(in: at.addingTimeInterval(-3600)...at).last {
            lines.append("Glucose \(formatMmolPerL(latest.value))\(latest.trend.arrowText.map { " \($0)" } ?? "") \(latest.trend.label), read \(clock.format(latest.timestamp, "HH:mm")).")
        } else {
            lines.append("No Reading in the hour before.")
        }
        let boluses = history.doses(in: at.addingTimeInterval(-lookback)...at).filter { $0.kind == .bolus }
        let model = ExponentialInsulinModel(peak: therapy.insulinPeak, duration: therapy.insulinDuration)
        let insulinOnBoard = forecast?.insulinOnBoard ?? boluses.reduce(0) { $0 + $1.units * model.remainingFraction(after: at.timeIntervalSince($1.timestamp)) }
        let eaten = meals.filter(\.isEaten)
        let carbsOnBoard = forecast?.carbsOnBoard ?? eaten.reduce(0) { $0 + $1.carbsGrams - $1.carbsAbsorbed(at: at, therapy: therapy) }
        lines.append("Insulin on Board \(String(format: "%.1f", insulinOnBoard)) u (bolus only), Carbs on Board \(formatGrams(carbsOnBoard)) g.")
        if let forecast {
            lines += forecastLines(forecast, thresholds: settings.thresholds, clock: clock)
        } else {
            lines.append("No Forecast: it needs complete Therapy Settings and a fresh, in-range Reading at that time.")
        }
        lines.append(contentsOf: therapyLines(settings, version: version, clock: clock))
        return lines.joined(separator: "\n")
    }

    static func versionInEffect(_ versions: [TherapyVersion], at date: Date) -> TherapyVersion? {
        versions.filter { $0.date <= date }.max { $0.date < $1.date }
    }

    static func forecastLines(_ forecast: Forecast, thresholds: Thresholds, clock: LocalClock) -> [String] {
        guard let anchor = forecast.points.first else { return [] }
        let horizons = [30, 60, 90, 120, 180].compactMap { minutes -> String? in
            let target = anchor.date.addingTimeInterval(Double(minutes) * 60)
            guard let point = forecast.points.first(where: { abs($0.date.timeIntervalSince(target)) < forecastStep / 2 }) else { return nil }
            return "+\(minutes) min \(formatMmolPerL(point.value)) (\(formatMmolPerL(point.lower))–\(formatMmolPerL(point.upper)))"
        }
        var lines = ["Forecast from the \(clock.format(anchor.date, "HH:mm")) Reading: " + horizons.joined(separator: ", ") + "."]
        var outlook: [String] = []
        if forecast.eventual.isFinite { outlook.append("settles around \(formatMmolPerL(forecast.eventual))") }
        if let rate = forecast.trendRate { outlook.append("CGM trend \(String(format: "%+.2f", rate)) mmol/L per min") }
        if let low = forecast.lowWarningCrossing { outlook.append("below \(formatMmolPerL(thresholds.low)) at \(clock.format(low, "HH:mm"))") }
        if let high = forecast.highCrossing { outlook.append("above \(formatMmolPerL(thresholds.high)) at \(clock.format(high, "HH:mm"))") }
        if forecast.isUncertain { outlook.append("trend and model disagree, less certain than usual") }
        if !outlook.isEmpty { lines.append("Forecast " + outlook.joined(separator: "; ") + ".") }
        return lines
    }

    static func therapyLines(_ settings: Settings, version: TherapyVersion?, clock: LocalClock) -> [String] {
        let therapy = settings.therapy
        let dosing = settings.dosing
        let thresholds = settings.thresholds
        var source = "current Therapy Settings"
        if let version {
            source = version.isBaseline ? "Therapy Settings from before versions were kept" : "Therapy Settings version of \(clock.format(version.date)) (\(version.evidence))"
        }
        return [
            "In effect: \(source).",
            [
                therapy.carbRatio.map { "carb ratio 1 u per \(formatTherapyNumber($0)) g" } ?? "carb ratio not set",
                therapy.insulinSensitivity.map { "insulin sensitivity 1 u lowers \(formatTherapyNumber($0)) mmol/L" } ?? "insulin sensitivity not set",
                "insulin peak \(Int(therapy.insulinPeak / 60)) min, duration \(formatTherapyNumber(therapy.insulinDuration / 3600)) h",
                "carb absorption fast \(formatTherapyNumber(therapy.fastCarbAbsorptionTime / 3600)) h, normal \(formatTherapyNumber(therapy.carbAbsorptionTime / 3600)) h, slow \(formatTherapyNumber(therapy.slowCarbAbsorptionTime / 3600)) h",
            ].joined(separator: "; ") + ".",
            "Dosing (current): target \(formatMmolPerL(dosing.targetGlucose)), pen step \(formatUnits(dosing.penStep)) u, max single dose \(formatUnits(dosing.maxSingleDose)) u. Bands: low <\(formatMmolPerL(thresholds.low)), high >\(formatMmolPerL(thresholds.high)).",
        ]
    }

    static let learnedTherapy = MCPTool(
        name: "get_learned_therapy",
        title: "Learned settings and calibration",
        description: """
        What the app learns from History: insulin sensitivity and carb ratio estimated from correction and meal episodes (by time of day), \
        suggestions the user has not accepted, the latest Therapy Proposal (propose_therapy_settings) and what became of it, \
        the Forecast calibration proposal waiting for approval in the app, every Therapy Settings \
        version and the recent change log. Read-only: approving or rejecting happens in the app. The calibration searches 90 days and can take a while.
        """,
        properties: timeZoneProperty.merging([
            "include_calibration": Schema.boolean("Run the Forecast calibration for the proposal. Default true."),
            "calibration_report": Schema.boolean("Also include the calibration's full tables. Default false."),
        ]) { $1 }
    ) { tool, arguments in
        let (clock, glooko) = try await context(tool, arguments)
        let now = tool.now
        let settings = try await tool.data.settings()
        let includeCalibration = try arguments.bool("include_calibration") ?? true
        let lookback = (includeCalibration ? CalibrationOptions.default.lookback : ForecastLearningOptions.default.lookback) + 86400
        let history = try await tool.data.history(in: now.addingTimeInterval(-lookback)...now, glooko: glooko)
        let meals = try await tool.data.meals(in: now.addingTimeInterval(-lookback)...now)
        let estimate = estimateTherapy(history: history, meals: meals, settings: settings, now: now)
        let learning = learnForecastParameters(history: history, meals: meals, settings: settings, now: now)

        var lines = ["# Learned Therapy Settings, \(clock.format(now)) \(clock.zoneLabel(at: now))"]
        lines += therapyLines(settings, version: nil, clock: clock)
        lines.append("")
        lines.append("## Estimated from episodes (last \(Int(TherapyEstimationOptions.default.lookback / 86400)) days, recent ones weigh more)")
        for quantity in TherapyQuantity.learnedFromEpisodes {
            guard let value = estimate.estimate(quantity) else {
                lines.append("- \(quantity.name): not enough episodes.")
                continue
            }
            var line = "- \(quantity.name): \(quantity.format(value.value)) from \(value.episodeCount) episodes, middle half \(formatTherapyNumber(value.spread.lowerBound))–\(formatTherapyNumber(value.spread.upperBound)), relative error \(formatRelativeError(value.relativeStandardError))"
            line += value.hasEnoughEvidence ? "." : " (not enough evidence to suggest)."
            if !value.byTimeOfDay.isEmpty {
                line += " By time of day: " + value.byTimeOfDay.map { "\($0.timeOfDay.rawValue) \(formatTherapyNumber($0.value)) (\($0.episodeCount))" }.joined(separator: ", ") + "."
            }
            lines.append(line)
        }
        if estimate.unresolvedMealEpisodes > 0 {
            lines.append("\(estimate.unresolvedMealEpisodes) meal episodes wait for a known insulin sensitivity.")
        }
        let suggestions = settings.visibleSuggestions(estimate, forecastLearning: learning)
        lines.append("")
        lines.append("## Suggestions not accepted")
        lines += suggestions.isEmpty ? ["None."] : suggestions.map { "- \($0.text)" }

        lines.append("")
        lines.append("## Therapy proposal")
        lines.append(proposalLine(settings, clock: clock))

        if includeCalibration {
            lines.append("")
            lines.append("## Forecast calibration")
            let report = calibrateForecast(history: history, meals: meals, settings: settings, now: now)
            if let proposal = settings.visibleProposal(report) {
                lines.append("Proposal waiting for approval in the app (\(proposal.evidence)):")
                lines += proposal.changes.map { "- \($0.quantity.name): \($0.quantity.format($0.current)) → \($0.quantity.format($0.proposed))" }
            } else if report == nil {
                lines.append("Not run: Therapy Settings are incomplete.")
            } else {
                lines.append("No proposal: the current settings fit as well as anything within reach, or the last proposal was rejected.")
            }
            if let report, try arguments.bool("calibration_report") == true {
                lines.append("")
                lines.append(report.markdown)
            }
        }

        let kept = settings.therapyLearning
        lines.append("")
        lines.append("## Therapy Settings versions, oldest first")
        if kept.versions.isEmpty {
            lines.append("None kept yet.")
        } else {
            for version in kept.versions {
                let therapy = version.therapy
                let when = version.isBaseline ? "before versions were kept" : clock.format(version.date)
                let values = [
                    therapy.carbRatio.map { "CR \(formatTherapyNumber($0))" },
                    therapy.insulinSensitivity.map { "ISF \(formatTherapyNumber($0))" },
                    "peak \(Int(therapy.insulinPeak / 60)) min",
                    "duration \(formatTherapyNumber(therapy.insulinDuration / 3600)) h",
                    "absorption \(formatTherapyNumber(therapy.fastCarbAbsorptionTime / 3600))/\(formatTherapyNumber(therapy.carbAbsorptionTime / 3600))/\(formatTherapyNumber(therapy.slowCarbAbsorptionTime / 3600)) h",
                ].compactMap(\.self).joined(separator: ", ")
                lines.append("- \(when): \(values) — \(version.evidence)")
            }
        }
        let changes = kept.changes.sorted { $0.date > $1.date }.prefix(15)
        if !changes.isEmpty {
            lines.append("")
            lines.append("## Recent changes, newest first")
            for change in changes {
                let old = change.old.map { change.quantity.format($0) } ?? "unset"
                let new = change.new.map { change.quantity.format($0) } ?? "unset"
                lines.append("- \(clock.format(change.date)) \(change.quantity.name) \(old) → \(new) (\(change.evidence))")
            }
        }
        if !kept.excludedDays.isEmpty {
            lines.append("")
            lines.append("Days left out of calibration: " + kept.excludedDays.map { "\($0.day) (\($0.reason.label))" }.joined(separator: ", ") + ".")
        }
        return lines.joined(separator: "\n")
    }

    static func proposalLine(_ settings: Settings, clock: LocalClock) -> String {
        guard let proposal = settings.therapyProposal else { return "None made." }
        let made = "made \(clock.format(proposal.date)) by \(proposal.source): \(proposal.changeSummary) — \(proposal.reason)"
        let decided = proposal.decidedAt.map { " on \(clock.format($0))" } ?? ""
        switch proposal.status {
        case .approved: return "Approved\(decided); \(made)"
        case .rejected: return "Rejected\(decided); \(made)"
        case .pending:
            return settings.visibleTherapyProposal == nil
                ? "Out of date (the settings changed since), never decided; \(made)"
                : "Waiting for approval in the app; \(made)"
        }
    }
}
