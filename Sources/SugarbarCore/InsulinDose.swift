import Foundation

public enum InsulinKind: String, Codable, Sendable {
    case bolus
    case basal
}

public enum DoseOrigin: String, Codable, Sendable {
    case glooko
    case manual
    case pen
}

/// One injection: scanned from the pen by sugarbar, from Glooko (a pen dose synced over NFC, or one typed
/// into the Glooko app), or entered in sugarbar before the pen is synced. Timing is when the pen fired, not when it synced.
public struct InsulinDose: Equatable, Sendable, Codable, Identifiable {
    public let kind: InsulinKind
    public let units: Double
    public let timestamp: Date
    public let insulinName: String?
    public let deviceName: String?
    public let origin: DoseOrigin
    public let entryId: UUID?
    /// Set only on a Dose sugarbar scanned from the pen itself.
    public let pen: PenDoseInfo?
    /// Nil for the first Glooko Dose at its kind and time, so it keeps the id Doses had before numbering.
    private let occurrence: Int?

    public init(kind: InsulinKind, units: Double, timestamp: Date, insulinName: String?, deviceName: String?, occurrence: Int = 0) {
        self.kind = kind
        self.units = units
        self.timestamp = timestamp
        self.insulinName = insulinName
        self.deviceName = deviceName
        self.origin = .glooko
        self.entryId = nil
        self.pen = nil
        self.occurrence = occurrence > 0 ? occurrence : nil
    }

    public static func manual(
        kind: InsulinKind,
        units: Double,
        timestamp: Date,
        insulinName: String?,
        entryId: UUID = UUID()
    ) -> InsulinDose {
        InsulinDose(kind: kind, units: units, timestamp: timestamp, insulinName: insulinName, entryId: entryId)
    }

    private init(kind: InsulinKind, units: Double, timestamp: Date, insulinName: String?, entryId: UUID) {
        self.kind = kind
        self.units = units
        self.timestamp = timestamp
        self.insulinName = insulinName
        self.deviceName = nil
        self.origin = .manual
        self.entryId = entryId
        self.pen = nil
        self.occurrence = nil
    }

    /// `deviceName` is what the user calls the pen.
    public static func scanned(kind: InsulinKind, units: Double, timestamp: Date, insulinName: String?, deviceName: String, pen: PenDoseInfo) -> InsulinDose {
        InsulinDose(kind: kind, units: units, timestamp: timestamp, insulinName: insulinName, deviceName: deviceName, pen: pen)
    }

    private init(kind: InsulinKind, units: Double, timestamp: Date, insulinName: String?, deviceName: String, pen: PenDoseInfo) {
        self.kind = kind
        self.units = units
        self.timestamp = timestamp
        self.insulinName = insulinName
        self.deviceName = deviceName
        self.origin = .pen
        self.entryId = nil
        self.pen = pen
        self.occurrence = nil
    }

    /// Lines written before manual entry existed carry no origin and are Glooko Doses.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(InsulinKind.self, forKey: .kind)
        units = try container.decode(Double.self, forKey: .units)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        insulinName = try container.decodeIfPresent(String.self, forKey: .insulinName)
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
        origin = try container.decodeIfPresent(DoseOrigin.self, forKey: .origin) ?? .glooko
        entryId = try container.decodeIfPresent(UUID.self, forKey: .entryId)
        pen = try container.decodeIfPresent(PenDoseInfo.self, forKey: .pen)
        occurrence = try container.decodeIfPresent(Int.self, forKey: .occurrence).flatMap { $0 > 0 ? $0 : nil }
    }

    /// A Glooko Dose is keyed by kind, time and its place among Doses sharing both, so a re-sync
    /// replaces it; a manual one keeps its identity across edits, and two entered in the same minute stay apart.
    /// A scanned one is keyed by the pen, its clock and the units, so every scan gives it the same id whatever the phone's clock says.
    public var id: String {
        if let pen {
            let tenths = Int((units * 10).rounded())
            return "\(scannedDoseIdPrefix)\(pen.serial)-\(pen.epoch)-\(pen.penTime)-\(tenths)\(pen.twin > 0 ? "#\(pen.twin)" : "")"
        }
        if origin == .manual, let entryId { return "\(manualDoseIdPrefix)\(entryId.uuidString)" }
        return occurrence.map { "\(sameTimeKey)#\($0)" } ?? sameTimeKey
    }

    /// What Glooko Doses of one kind at one time share; their ids differ only in the number after it.
    var sameTimeKey: String { "\(kind.rawValue)-\(timestamp.timeIntervalSince1970)" }

    public var isManual: Bool { origin == .manual }

    /// Scanned from the pen by sugarbar, rather than read from Glooko.
    public var isScanned: Bool { origin == .pen }

    public var isFromGlooko: Bool { origin == .glooko }

    /// Fired by a pen, whichever way it got here.
    public var isFromPen: Bool { deviceName != nil }

    /// A priming shot, or an entry the user does not want counted.
    public var isLeftOut: Bool { pen?.isLeftOut == true }

    func with(pen: PenDoseInfo) -> InsulinDose {
        .scanned(kind: kind, units: units, timestamp: timestamp, insulinName: insulinName, deviceName: deviceName ?? pen.serial, pen: pen)
    }
}

let manualDoseIdPrefix = "manual-"
let scannedDoseIdPrefix = "pen-"

/// Numbers Glooko Doses that share a kind and time, ordered by their content so the same Glooko
/// response numbers them the same way every time. Glooko carries no record id.
func numberingSameTimeDoses(_ doses: [InsulinDose]) -> [InsulinDose] {
    let groups = Dictionary(grouping: doses, by: \.sameTimeKey)
    return groups.values.flatMap { group in
        group
            .sorted { ($0.units, $0.deviceName ?? "", $0.insulinName ?? "") < ($1.units, $1.deviceName ?? "", $1.insulinName ?? "") }
            .enumerated()
            .map { index, dose in
                InsulinDose(kind: dose.kind, units: dose.units, timestamp: dose.timestamp, insulinName: dose.insulinName, deviceName: dose.deviceName, occurrence: index)
            }
    }
    .chronological()
}

extension Sequence<InsulinDose> {
    /// Doses can share a timestamp, and stores hold them in a `Dictionary`: the id breaks the tie.
    func chronological() -> [InsulinDose] {
        sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
    }
}

/// A manual Dose stands in for its Pen Dose until Glooko has it: a Glooko Dose of the same kind and
/// units within this window supersedes it. Pen clocks drift and people log a little late.
public let manualDoseMatchTolerance: TimeInterval = 20 * 60

/// A scanned Dose and Glooko's copy of it both take their time from the pen's clock, each by the clock of the phone
/// that read it, so they differ by little more than what the pen drifted between the two scans.
public let scannedDoseMatchTolerance: TimeInterval = 10 * 60

/// Counts each injection once. The best copy wins: scanned from the pen, then from Glooko, then entered by hand.
///
/// - A Glooko Dose that is only the Sync Server's copy of a manual Dose (an echo) goes first.
/// - A scanned entry replaces one pen Dose from Glooko. One that is left out does too, or a priming shot would come back through Glooko.
/// - A scanned Dose replaces one Dose typed into Glooko, which is also what the Sync Server's own copy of it looks like.
/// - A manual Dose gives way to one scanned Dose or Glooko Dose of the same kind and units, closest in time first.
///
/// Doses whose units differ are all kept.
public func reconcileDoses(
    _ doses: [InsulinDose],
    tolerance: TimeInterval = manualDoseMatchTolerance,
    echoes: Set<GlookoEcho> = [],
    glookoTimeZone: TimeZone? = nil
) -> [InsulinDose] {
    let doses = echoes.isEmpty ? doses : doses.filter { dose in
        !dose.isFromGlooko || dose.isFromPen || !echoes.contains { $0.matches(dose, timeZone: glookoTimeZone) }
    }
    let matches = DoseMatches(doses, tolerance: tolerance, glookoTimeZone: glookoTimeZone)
    return doses.filter { !$0.isLeftOut && !matches.replaced.contains($0.id) }.chronological()
}

/// Which Doses are copies of a better one, by id.
struct DoseMatches {
    /// Scanned entry to the pen Dose Glooko has for it.
    private(set) var penCopies: [String: String] = [:]
    /// Scanned entry to the Dose typed into Glooko for it, or the Sync Server's own copy.
    private(set) var typedCopies: [String: String] = [:]
    /// Manual Dose to the scanned or Glooko Dose it gives way to.
    private(set) var manual: [String: String] = [:]
    private(set) var replaced: Set<String> = []

    init(_ doses: [InsulinDose], tolerance: TimeInterval = manualDoseMatchTolerance, glookoTimeZone: TimeZone?) {
        let scanned = doses.filter(\.isScanned)
        let counted = scanned.filter { !$0.isLeftOut }
        var glooko = doses.filter(\.isFromGlooko)
        if !scanned.isEmpty {
            let gap = { (scan: InsulinDose, copy: InsulinDose) in glookoGap(scan.timestamp, copy.timestamp, timeZone: glookoTimeZone) }
            let fromPen = glooko.filter(\.isFromPen)
            let covered = Set(pairedDoses(scanned, fromPen, tolerance: scannedDoseMatchTolerance, gap: gap).values)
            // All together decide which copies are covered, so none is left to count twice. Who gets the credit is another
            // matter: of a priming shot and a Dose of the same units, Glooko has the Dose.
            penCopies = pairedDoses(counted, fromPen.filter { covered.contains($0.id) }, tolerance: scannedDoseMatchTolerance, gap: gap)
            let credited = Set(penCopies.values)
            let rest = fromPen.filter { covered.contains($0.id) && !credited.contains($0.id) }
            penCopies.merge(pairedDoses(scanned.filter(\.isLeftOut), rest, tolerance: scannedDoseMatchTolerance, gap: gap)) { counted, _ in counted }
            let typed = glooko.filter { !$0.isFromPen }
            typedCopies = pairedDoses(counted, typed, tolerance: tolerance, gap: gap)
            // The Sync Server's copy of an entry left out since it was sent, until Glooko has dropped it.
            let taken = Set(typedCopies.values)
            let stale = pairedDoses(scanned.filter(\.isLeftOut), typed.filter { !taken.contains($0.id) }, tolerance: 60, gap: gap)
            typedCopies.merge(stale) { counted, _ in counted }
            replaced = covered.union(typedCopies.values)
            glooko.removeAll { replaced.contains($0.id) }
        }
        let others = counted + glooko
        let candidates = doses.filter(\.isManual).flatMap { entry in
            others.compactMap { synced -> (manual: String, other: String, gap: TimeInterval)? in
                let gap = abs(synced.timestamp.timeIntervalSince(entry.timestamp))
                guard isSameAmount(synced, entry), gap <= tolerance else { return nil }
                return (entry.id, synced.id, gap)
            }
        }
        var used: Set<String> = []
        for pair in candidates.sorted(by: { ($0.gap, $0.manual, $0.other) < ($1.gap, $1.manual, $1.other) })
        where manual[pair.manual] == nil && !used.contains(pair.other) {
            manual[pair.manual] = pair.other
            used.insert(pair.other)
        }
        replaced.formUnion(manual.keys)
    }
}

func isSameAmount(_ a: InsulinDose, _ b: InsulinDose) -> Bool {
    a.kind == b.kind && abs(a.units - b.units) < 0.01
}

/// Glooko keeps local clock times, so in the hour DST repeats a time can read back as the other pass of the same clock.
public func glookoGap(_ date: Date, _ inGlooko: Date, timeZone: TimeZone?) -> TimeInterval {
    let gap = inGlooko.timeIntervalSince(date)
    guard let timeZone else { return abs(gap) }
    let shift = TimeInterval(timeZone.secondsFromGMT(for: inGlooko) - timeZone.secondsFromGMT(for: date))
    return min(abs(gap), abs(gap + shift))
}

private func pairedDoses(
    _ scanned: [InsulinDose], _ copies: [InsulinDose], tolerance: TimeInterval, gap: (InsulinDose, InsulinDose) -> TimeInterval
) -> [String: String] {
    guard !copies.isEmpty else { return [:] }
    let candidates = Dictionary(grouping: copies) { [$0.kind.rawValue, "\(Int(($0.units * 10).rounded()))"] }
    let pairs = scanned.flatMap { scan in
        (candidates[[scan.kind.rawValue, "\(Int((scan.units * 10).rounded()))"]] ?? []).compactMap { copy -> (String, String, TimeInterval)? in
            let gap = gap(scan, copy)
            return gap <= tolerance ? (scan.id, copy.id, gap) : nil
        }
    }
    return closestPairs(pairs)
}

/// Pairs as many as possible one to one, close ones first. Taking only the closest would leave one of two equal
/// Doses minutes apart without its partner once the pen's clock has drifted, and so count it twice.
public func closestPairs(_ candidates: [(left: String, right: String, gap: TimeInterval)]) -> [String: String] {
    let sorted = candidates.sorted { ($0.gap, $0.left, $0.right) < ($1.gap, $1.left, $1.right) }
    var rightOf: [String: String] = [:]
    var leftOf: [String: String] = [:]
    for pair in sorted where rightOf[pair.left] == nil && leftOf[pair.right] == nil {
        rightOf[pair.left] = pair.right
        leftOf[pair.right] = pair.left
    }
    let options = Dictionary(grouping: sorted, by: \.left).mapValues { $0.map(\.right) }
    func findPartner(for left: String, visited: inout Set<String>) -> Bool {
        for right in options[left] ?? [] where visited.insert(right).inserted {
            if let holder = leftOf[right], !findPartner(for: holder, visited: &visited) { continue }
            rightOf[left] = right
            leftOf[right] = left
            return true
        }
        return false
    }
    for left in options.keys.sorted() where rightOf[left] == nil {
        var visited: Set<String> = []
        _ = findPartner(for: left, visited: &visited)
    }
    return rightOf
}

/// Every dose within `tolerance` of a hovered date, oldest first.
public func insulinDoses(near date: Date, in doses: [InsulinDose], tolerance: TimeInterval) -> [InsulinDose] {
    doses
        .filter { abs($0.timestamp.timeIntervalSince(date)) <= tolerance }
        .sorted { $0.timestamp < $1.timestamp }
}

public struct InsulinTotals: Equatable, Sendable {
    public let bolus: Double
    public let basal: Double
}

public func insulinTotals(_ doses: [InsulinDose]) -> InsulinTotals {
    InsulinTotals(
        bolus: doses.filter { $0.kind == .bolus }.reduce(0) { $0 + $1.units },
        basal: doses.filter { $0.kind == .basal }.reduce(0) { $0 + $1.units }
    )
}

public func formatUnits(_ units: Double) -> String {
    units == units.rounded() ? String(format: "%.0f", units) : String(format: "%.1f", units)
}

public let doseLookback: TimeInterval = 24 * 3600
