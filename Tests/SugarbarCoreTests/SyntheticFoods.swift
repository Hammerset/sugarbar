import Foundation

@testable import SugarbarCore

struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func normal() -> Double {
        let u = Double.random(in: 1e-9..<1, using: &self)
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * Double.random(in: 0..<1, using: &self))
    }
}

/// Made-up days with one Meal of one Food each, whose carbs act `size` times as logged and take
/// `time` times as long; nothing here comes from a person.
struct SyntheticFoodHistory {
    var size = 1.0
    var time = 1.0
    var days = 10
    /// Spread of carbs and insulin from day to day, as a share.
    var dayVariation = 0.0
    var sensorNoise = 0.0
    var baseline = 7.0
    var bolusUnits: Double?
    var seed: UInt64 = 1
    var therapy = TherapySettings(insulinSensitivity: 2.5, carbRatio: 10)
    var food = Food(
        id: UUID(uuidString: "00000000-0000-0000-0000-00000000F00D")!, name: "Porridge", basis: .portion,
        nutrients: Nutrients(carbsGrams: 45), createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    static let firstDay = Date(timeIntervalSince1970: 1_767_225_600)

    func mealTime(_ day: Int) -> Date { Self.firstDay.addingTimeInterval(Double(day) * 86400 + 8 * 3600) }
    var end: Date { Self.firstDay.addingTimeInterval(Double(days) * 86400) }

    var settings: Settings {
        var settings = Settings.default
        settings.therapy = therapy
        return settings
    }

    func data(settings changed: Settings? = nil, notes: [ContextNote] = [], extraMeals: [Meal] = [], extraDoses: [InsulinDose] = [], edit: (inout [Meal]) -> Void = { _ in }) -> FoodResponseData {
        var random = SeededRandom(state: seed)
        let model = ExponentialInsulinModel(peak: therapy.insulinPeak, duration: therapy.insulinDuration)
        let sensitivity = therapy.insulinSensitivity!
        let carbRise = sensitivity / therapy.carbRatio!
        let carbs = food.nutrients.carbsGrams!
        var (readings, doses, meals): ([Reading], [InsulinDose], [Meal]) = ([], [], [])
        for day in 0..<days {
            let start = mealTime(day)
            let units = bolusUnits ?? carbs / therapy.carbRatio!
            let id = UUID(uuidString: String(format: "00000000-0000-0000-0001-%012X", day))!
            meals.append(Meal(id: id, timestamp: start, carbsGrams: carbs, summary: food.name, foods: [food.logged(FoodAmount(1, .portion))]))
            doses.append(InsulinDose(kind: .bolus, units: units, timestamp: start, insulinName: nil, deviceName: nil))
            let carbVariation = max(0.3, 1 + dayVariation * random.normal())
            let insulinVariation = max(0.3, 1 + dayVariation * random.normal())
            var noise = 0.0
            for minute in stride(from: -120, through: 420, by: 5) {
                let elapsed = Double(minute) * 60
                noise = 0.8 * noise + 0.6 * sensorNoise * random.normal()
                let absorbed = min(max(elapsed / (therapy.carbAbsorptionTime * time), 0), 1)
                let value = baseline + carbs * size * carbVariation * carbRise * absorbed
                    - units * insulinVariation * sensitivity * (1 - model.remainingFraction(after: elapsed)) + noise
                readings.append(Reading(value: min(max(value, 2.3), 27), timestamp: start.addingTimeInterval(elapsed), trend: .notDetermined))
            }
        }
        meals += extraMeals
        edit(&meals)
        return FoodResponseData(
            readings: readings, doses: doses + extraDoses, meals: meals, notes: notes,
            settings: changed ?? settings, now: end.addingTimeInterval(86400), calendar: Self.calendar
        )
    }
}
