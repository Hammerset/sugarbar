#if DEBUG && targetEnvironment(simulator)
import Foundation
import SugarbarCore
import SugarbarUI

/// A made-up pen for the Simulator, which has no NFC: launch with `-penScanDemo first` (or `known`, `default`, `other`, `priming`, `flush`, `interrupted`, `drift`).
/// The pen answers the real reader command by command. History is kept in memory only.
@MainActor
enum PenScanDemo {
    static let model: GlucoseViewModel? = UserDefaults.standard.string(forKey: "penScanDemo").map { makeModel($0) }

    private static func makeModel(_ scenario: String) -> GlucoseViewModel {
        let history = InMemoryHistoryStore()
        let now = Date()
        let ago = { (minutes: Double) in now.addingTimeInterval(-minutes * 60) }
        history.append(readings: stride(from: 0.0, through: 24 * 60, by: 5).map { minutes in
            Reading(value: 7 + 1.8 * sin(minutes / 90) + 0.6 * sin(minutes / 23), timestamp: ago(minutes), trend: .stable)
        })
        let clock = 20_000_000
        var log: [(minutes: Double, units: Double)] = [
            (35, 6.5), (35.2, 2), (270, 4), (270.1, 2), (560, 8), (560.2, 2), (1470, 7), (1470.2, 2), (1700, 5.5), (2010, 9), (2010.2, 2), (2900, 6), (4400, 4.5),
        ]
        if scenario == "flush" { log = log.flatMap { $0.minutes == 1700 ? [(minutes: 1700, units: 2), (minutes: 1700.3, units: 5), (minutes: 1700.6, units: 5)] : [$0] } }
        if scenario == "priming" { log = [(minutes: 4, units: 1), (minutes: 4.3, units: 2), (minutes: 12, units: 2), (minutes: 17, units: 2), (minutes: 20, units: 2), (minutes: 20.3, units: 5), (minutes: 20.6, units: 5)] + log }
        if scenario == "interrupted" { for index in 1...40 { log.append((minutes: 4400 + Double(index) * 300, units: Double(index % 9 + 3))) } }
        let lag = scenario == "drift" ? 900 : 0
        func reading(_ minutes: Double) -> PenReading {
            let entries = log.filter { $0.minutes > minutes }.map { PenLogEntry(penTime: clock - Int($0.minutes * 60), units: $0.units) }
            let penClock = clock - Int(minutes * 60) - lag
            return PenReading(serial: "DEMO01", model: "NovoPen", penClock: penClock, readAt: ago(minutes), entries: entries, isComplete: true)
        }
        if ["first", "interrupted", "default", "other", "flush"].contains(scenario) {
            let pen = { (units: Double, minutes: Double) in InsulinDose(kind: scenario == "other" ? .basal : .bolus, units: units, timestamp: ago(minutes), insulinName: "Fiasp", deviceName: "NovoPen Echo Plus") }
            history.append(doses: [pen(8, 561), pen(7, 1470), pen(9, 2011), .manual(kind: .bolus, units: 6.5, timestamp: ago(28), insulinName: "Fiasp")])
        } else {
            let earlier = reading(400)
            let pen = Pen(reading: earlier, name: "Mealtime pen", kind: .bolus, insulinName: "Fiasp", importDays: 30, now: earlier.readAt)
            history.commit(history.penImport(of: earlier, pen: pen, isFirstScan: true))
        }
        let entries = log.map { SyntheticPen.Entry(penTime: clock - Int($0.minutes * 60), units: $0.units) }
        let defaults = UserDefaults(suiteName: "penScanDemo")!
        PenInsulin.save(["default", "other", "flush"].contains(scenario) ? PenInsulin(kind: .bolus, name: "Fiasp") : nil, to: defaults)
        return GlucoseViewModel(
            historyStore: history, penScanner: Scanner(clock: clock, entries: entries, breaksOff: scenario == "interrupted"), penDefaults: defaults
        )
    }

    private final class Scanner: PenScanner {
        let isAvailable = true
        private(set) var lastLog: String?
        private let clock: Int
        private let entries: [SyntheticPen.Entry]
        private var breaksOff: Bool

        init(clock: Int, entries: [SyntheticPen.Entry], breaksOff: Bool) {
            self.clock = clock
            self.entries = entries
            self.breaksOff = breaksOff
        }

        func scan(since: @escaping @Sendable (String, Int) -> Int?) async throws -> PenReading {
            // Breaks off in the middle of the log; the second try gets it all.
            let dropAfter = max(UserDefaults.standard.integer(forKey: "penScanDrop"), 0) == 0 ? 40 : UserDefaults.standard.integer(forKey: "penScanDrop")
            let pen = SyntheticPen(serial: "DEMO01", clock: clock, entries: entries, dropAfter: breaksOff ? dropAfter : nil, delay: .milliseconds(15))
            breaksOff = false
            let recorder = RecordingPenTransport(pen)
            defer { Task { lastLog = await recorder.log } }
            return try await PenReader(transport: recorder).read(since: since)
        }
    }
}
#endif
