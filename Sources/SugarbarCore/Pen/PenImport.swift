import Foundation

public extension Pen {
    /// How far back the first scan reads; the user then chooses how much of it to import.
    static let firstScanDays = 30
    static let defaultImportDays = 14

    /// A pen seen for the first time, set up by the user.
    init(reading: PenReading, name: String, kind: InsulinKind, insulinName: String?, importDays: Int, now: Date = Date()) {
        self.init(
            serial: reading.serial, name: name, kind: kind, insulinName: insulinName, settingsChangedAt: now,
            epoch: 0, importFrom: max(0, reading.penClock - importDays * 86400), completeThrough: nil,
            lastClock: reading.penClock, lastReadAt: reading.readAt, lastReadWasIncomplete: true, lastCompleteReadAt: nil
        )
    }
}

/// How far back a scan must read, before the pen has said more than its serial and clock.
public func penTimeNeeded(clock: Int, pen: Pen?) -> Int {
    guard let pen, clock >= pen.lastClock else { return max(0, clock - Pen.firstScanDays * 86400) }
    return pen.neededSince
}

/// What importing one scan would change, for the user to look at first or straight to `commit(_:)`.
public struct PenImport: Equatable, Sendable {
    public enum Warning: Equatable, Sendable {
        /// Seconds the pen's clock gained on the phone's since the last scan.
        case clockDrift(seconds: Int)
        case clockStartedOver
        /// Glooko has this many of the entries as the other kind of insulin.
        case otherKindInGlooko(count: Int)

        public var message: String {
            switch self {
            case let .clockDrift(seconds):
                "Since the last scan the pen's clock and this iPhone's have moved apart by \(max(1, abs(seconds) / 60)) min. Check that these times are right."
            case .clockStartedOver:
                "The pen's clock has started over, so these times may be wrong and Doses may already be here. Check them before importing."
            case let .otherKindInGlooko(count):
                "Glooko has \(count) of these Doses as the other kind of insulin. Check whether this pen holds rapid-acting or long-acting insulin."
            }
        }
    }

    public enum Copy: Equatable, Sendable {
        case penDoseInGlooko, typedIntoGlooko, enteredByHand
    }

    public struct Row: Equatable, Sendable, Identifiable {
        public var dose: InsulinDose
        public let isNew: Bool
        /// Already stored, and this scan counts it differently or has something to check.
        public let isChanged: Bool
        /// What was already here for the same injection. Only the scanned Dose counts.
        public let copy: Copy?
        public var id: String { dose.id }
    }

    public let reading: PenReading
    public private(set) var pen: Pen
    public let isFirstScan: Bool
    public let warnings: [Warning]
    /// Newest first.
    public private(set) var rows: [Row]

    /// The user looks before anything is saved.
    public var needsReview: Bool {
        isFirstScan || warnings.contains { if case .otherKindInGlooko = $0 { false } else { true } }
    }

    /// For a new pen set up from the user's default insulin, which skips the first scan's questions. Anything odd still
    /// asks, above all Glooko having the Doses as the other kind: this pen may not hold the default insulin.
    public var needsReviewWithDefaultInsulin: Bool { !warnings.isEmpty }

    /// Rows this scan adds or changes.
    public var news: [Row] { rows.filter { $0.isNew || $0.isChanged } }

    public mutating func setLeftOut(_ isLeftOut: Bool, id: String, now: Date = Date()) {
        guard let index = rows.firstIndex(where: { $0.id == id }), let info = rows[index].dose.pen else { return }
        rows[index].dose = rows[index].dose.with(pen: info.decided(leftOut: isLeftOut, now: now))
    }

    /// `pen` is the pen as set up or as stored; `stored` every Dose in History, not reconciled.
    public init(reading: PenReading, pen known: Pen, isFirstScan: Bool, stored: [InsulinDose], glookoTimeZone: TimeZone?) {
        var pen = known
        var warnings: [Warning] = []
        if !isFirstScan {
            let penElapsed = reading.penClock - known.lastClock
            let elapsed = reading.readAt.timeIntervalSince(known.lastReadAt)
            if penElapsed < 0 {
                warnings.append(.clockStartedOver)
                pen.epoch += 1
                pen.importFrom = 0
                pen.completeThrough = nil
            } else if abs(Double(penElapsed) - elapsed) > 120 + 0.001 * abs(elapsed) {
                warnings.append(.clockDrift(seconds: Int(Double(penElapsed) - elapsed)))
            }
        }
        pen.lastClock = reading.penClock
        pen.lastReadAt = reading.readAt
        pen.lastReadWasIncomplete = !reading.isComplete
        if reading.isComplete {
            pen.completeThrough = reading.penClock
            pen.lastCompleteReadAt = reading.readAt
        }

        let entries = reading.entries.filter { $0.penTime >= pen.importFrom }
        let existing = Dictionary(stored.filter(\.isScanned).map { ($0.id, $0) }) { $1 }
        let others = stored.filter { !$0.isScanned }
        let priming = primingMarks(entries)
        var twins: [String: Int] = [:]
        var doses: [InsulinDose] = entries.enumerated().map { index, entry in
            let key = "\(entry.penTime)-\(entry.units)"
            let info = PenDoseInfo(
                serial: pen.serial, epoch: pen.epoch, penTime: entry.penTime, twin: twins[key, default: 0],
                isLeftOut: priming[index] == .priming, mark: priming[index]
            )
            twins[key, default: 0] += 1
            let dose = InsulinDose.scanned(
                kind: pen.kind, units: entry.units, timestamp: reading.date(ofPenTime: entry.penTime),
                insulinName: pen.insulinName, deviceName: pen.name, pen: info
            )
            guard let known = existing[dose.id] else { return dose }
            return known.pen?.isDecidedByUser == true ? known : known.with(pen: info)
        }

        let enteredPriming = Self.primingEnteredByHand(doses, others: others, glookoTimeZone: glookoTimeZone)
        for index in doses.indices where doses[index].pen?.isDecidedByUser == false {
            let dose = doses[index]
            guard var info = dose.pen else { continue }
            if info.isLeftOut {
                guard enteredPriming.contains(dose.id) else { continue }
                info.isLeftOut = false
                info.mark = .primingButEntered
            } else if info.mark == nil, existing[dose.id]?.pen?.mark == .notInGlooko {
                info.mark = .notInGlooko
            }
            doses[index] = dose.with(pen: info)
        }

        let matches = DoseMatches(doses + others, glookoTimeZone: glookoTimeZone)
        let inGlooko = others.filter { $0.isFromGlooko && $0.isFromPen && $0.kind == pen.kind }.map(\.timestamp)
        for index in doses.indices where matches.penCopies[doses[index].id] == nil {
            let time = doses[index].timestamp
            guard var info = doses[index].pen, isFirstScan || info.awaitsAnswer, !info.isLeftOut, !info.isDecidedByUser,
                  let mark = info.mark.notInGlooko,
                  inGlooko.contains(where: { $0 < time && time.timeIntervalSince($0) < 86400 }),
                  inGlooko.contains(where: { $0 > time && $0.timeIntervalSince(time) < 86400 })
            else { continue }
            info.mark = mark
            doses[index] = doses[index].with(pen: info)
        }

        let otherKind = others.filter { $0.isFromGlooko && $0.isFromPen && $0.kind != pen.kind }
        let mismatches = doses.filter { dose in
            matches.penCopies[dose.id] == nil && otherKind.contains {
                abs($0.units - dose.units) < 0.01 && glookoGap(dose.timestamp, $0.timestamp, timeZone: glookoTimeZone) <= 120
            }
        }
        if mismatches.count > matches.penCopies.count { warnings.append(.otherKindInGlooko(count: mismatches.count)) }

        let entered = Set(matches.manual.values)
        self.reading = reading
        self.pen = pen
        self.isFirstScan = isFirstScan
        self.warnings = warnings
        rows = doses.map { dose in
            let copy: Copy? = matches.penCopies[dose.id] != nil ? .penDoseInGlooko
                : matches.typedCopies[dose.id] != nil ? .typedIntoGlooko
                : entered.contains(dose.id) ? .enteredByHand : nil
            let old = existing[dose.id]
            return Row(dose: dose, isNew: old == nil, isChanged: old != nil && old != dose, copy: copy)
        }
    }
}

private extension PenImport {
    /// Entries left out as priming shots that the user entered by hand, by id. An entered Dose that already has its counted
    /// partner is not one of them: with "2 u, 2 u" it is the second shot, and the first must stay out.
    static func primingEnteredByHand(_ doses: [InsulinDose], others: [InsulinDose], glookoTimeZone: TimeZone?) -> Set<String> {
        let entered = others.filter(\.isManual)
        guard !entered.isEmpty else { return [] }
        let partners = DoseMatches(doses + entered + others.filter { $0.isFromGlooko && $0.isFromPen }, glookoTimeZone: glookoTimeZone).manual
        let priming = doses.filter { $0.isLeftOut && $0.pen?.isDecidedByUser == false }
        let candidates = entered.filter { partners[$0.id] == nil }.flatMap { entry in
            priming.compactMap { shot -> (left: String, right: String, gap: TimeInterval)? in
                let gap = abs(entry.timestamp.timeIntervalSince(shot.timestamp))
                return isSameAmount(entry, shot) && gap <= manualDoseMatchTolerance ? (entry.id, shot.id, gap) : nil
            }
        }
        return Set(closestPairs(candidates).values)
    }
}

private extension PenDoseInfo.Mark? {
    /// The mark that also says Glooko lacks the Dose; nil when this one has nothing to do with that.
    var notInGlooko: PenDoseInfo.Mark? {
        switch self {
        case nil: .notInGlooko
        case .unsure: .unsureNotInGlooko
        default: nil
        }
    }
}

extension PenDoseInfo {
    func decided(leftOut: Bool, now: Date) -> PenDoseInfo {
        var info = self
        info.isLeftOut = leftOut
        info.mark = .user
        info.decidedAt = now
        return info
    }
}

/// Novo Nordisk's instructions ask for 2 units before an injection; people use up to that.
let primingUnits = 2.0
let primingGap = 120
/// A small shot with the next one this soon after may be priming that took a while.
let unsureGap = 600

/// What each entry (newest first) looks like when the same pen fired again soon after. Up to 2 units with another shot
/// within two minutes is priming, whatever the size of the next one, since real Doses can be as small; of a run only the
/// last counts. Glooko, too, keeps only the last shot of such a pair. More units, or a longer wait, leaves it to the user.
func primingMarks(_ entries: [PenLogEntry]) -> [PenDoseInfo.Mark?] {
    entries.indices.map { index in
        guard index > 0 else { return nil }
        let gap = entries[index - 1].penTime - entries[index].penTime
        let isSmall = entries[index].units <= primingUnits
        if gap <= primingGap { return isSmall ? .priming : .unsure }
        return isSmall && gap <= unsureGap ? .unsure : nil
    }
}

/// "Was this priming or a Dose?", about one shot.
public struct PenQuestion: Equatable, Sendable, Identifiable {
    public let dose: InsulinDose
    /// The shot that followed, and how many seconds later.
    public let nextUnits: Double?
    public let nextAfter: Int?

    public var id: String { dose.id }
    public var isMissingInGlooko: Bool { dose.pen?.mark == .unsureNotInGlooko }
}

/// What to ask the user about, newest first. `asked` keeps shots in the list that were answered while it is on screen.
public func penQuestions(in doses: [InsulinDose], asked: Set<String> = []) -> [PenQuestion] {
    let scanned = doses.filter(\.isScanned)
    return scanned.filter { $0.pen?.awaitsAnswer == true || asked.contains($0.id) }.chronological().reversed().map { dose in
        let next = scanned
            .filter { $0.id != dose.id && $0.pen!.serial == dose.pen!.serial && $0.pen!.epoch == dose.pen!.epoch && $0.pen!.penTime >= dose.pen!.penTime }
            .min { ($0.pen!.penTime, $0.id) < ($1.pen!.penTime, $1.id) }
        return PenQuestion(dose: dose, nextUnits: next?.units, nextAfter: next.map { $0.pen!.penTime - dose.pen!.penTime })
    }
}

public extension HistoryStore {
    func pen(serial: String) -> Pen? { pens().first { $0.serial == serial } }

    /// What a scan of a pen that is set up would change.
    func penImport(of reading: PenReading, pen: Pen, isFirstScan: Bool = false) -> PenImport {
        PenImport(reading: reading, pen: pen, isFirstScan: isFirstScan, stored: allDoses(), glookoTimeZone: glookoZones().timeZone)
    }

    /// Doses first: a pen is only marked as read once what it held is stored.
    func commit(_ penImport: PenImport) {
        let stored = Dictionary(allDoses().filter(\.isScanned).map { ($0.id, $0) }) { $1 }
        append(doses: penImport.rows.map(\.dose).map { dose in stored[dose.id].map { mergedPenDose(local: $0, remote: dose) } ?? dose })
        save(pen: pen(serial: penImport.pen.serial).map { penImport.pen.merged(with: $0) } ?? penImport.pen)
    }

    /// The user's own choice for one scanned entry; later scans keep it.
    @discardableResult
    func setLeftOut(_ isLeftOut: Bool, scannedDoseId id: String, now: Date = Date()) -> InsulinDose? {
        guard let dose = allDoses().first(where: { $0.id == id }), let info = dose.pen else { return nil }
        let changed = dose.with(pen: info.decided(leftOut: isLeftOut, now: now))
        append(doses: [changed])
        return changed
    }

    /// Changes how a pen is set up. Doses already imported keep the insulin they were given unless `includingDoses`.
    func update(pen: Pen, name: String, kind: InsulinKind, insulinName: String?, includingDoses: Bool, now: Date = Date()) {
        var pen = pen
        pen.name = name
        pen.kind = kind
        pen.insulinName = insulinName
        pen.settingsChangedAt = now
        save(pen: pen)
        guard includingDoses else { return }
        append(doses: scannedDoses(serial: pen.serial).compactMap { dose in
            dose.pen.map { .scanned(kind: kind, units: dose.units, timestamp: dose.timestamp, insulinName: insulinName, deviceName: name, pen: $0) }
        })
    }
}
