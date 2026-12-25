import Foundation
import Testing
@testable import SugarbarCore

struct PenImportTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let clock = 10_000_000

    /// Entries as (minutes ago, units), newest first.
    private func reading(
        _ entries: [(Double, Double)], serial: String = "TEST01", at date: Date? = nil, clock: Int? = nil, isComplete: Bool = true
    ) -> PenReading {
        let clock = clock ?? self.clock
        return PenReading(
            serial: serial, model: "NovoPen", penClock: clock, readAt: date ?? now,
            entries: entries.map { PenLogEntry(penTime: clock - Int($0.0 * 60), units: $0.1) }, isComplete: isComplete
        )
    }

    private func pen(_ reading: PenReading, kind: InsulinKind = .bolus, days: Int = 14) -> Pen {
        Pen(reading: reading, name: "My pen", kind: kind, insulinName: "Fiasp", importDays: days, now: now)
    }

    private func date(_ minutesAgo: Double) -> Date { now.addingTimeInterval(-minutesAgo * 60) }

    private func glooko(_ units: Double, _ minutesAgo: Double, kind: InsulinKind = .bolus, pen: Bool = true) -> InsulinDose {
        InsulinDose(kind: kind, units: units, timestamp: date(minutesAgo), insulinName: "Fiasp", deviceName: pen ? "NovoPen" : nil)
    }

    private func manual(_ units: Double, _ minutesAgo: Double) -> InsulinDose {
        .manual(kind: .bolus, units: units, timestamp: date(minutesAgo), insulinName: "Fiasp")
    }

    @discardableResult
    private func importFirst(_ reading: PenReading, into history: HistoryStore, kind: InsulinKind = .bolus, days: Int = 14) -> PenImport {
        let plan = history.penImport(of: reading, pen: pen(reading, kind: kind, days: days), isFirstScan: true)
        history.commit(plan)
        return plan
    }

    @discardableResult
    private func importAgain(_ reading: PenReading, into history: HistoryStore) -> PenImport {
        let plan = history.penImport(of: reading, pen: history.pen(serial: reading.serial)!)
        history.commit(plan)
        return plan
    }

    private func counted(_ history: HistoryStore) -> [Double] {
        history.doses(in: date(60 * 24 * 40)...now).map(\.units)
    }

    // MARK: Rescans and identity

    @Test func scanningAgainAddsOnlyWhatIsNew() {
        let history = InMemoryHistoryStore()
        let first = importFirst(reading([(60, 4.5), (300, 6)]), into: history)
        #expect(first.needsReview && !first.needsReviewWithDefaultInsulin)
        #expect(history.allDoses().allSatisfy { $0.deviceName == "My pen" && $0.insulinName == "Fiasp" })
        let before = history.allDoses()

        // An hour later by the phone, eight seconds less by the pen.
        let later = reading([(5, 3), (120 - 8 / 60, 4.5), (360 - 8 / 60, 6)], at: now.addingTimeInterval(3600), clock: clock + 3592)
        let plan = importAgain(later, into: history)
        #expect(!plan.needsReview)
        #expect(plan.news.map(\.dose.units) == [3])
        #expect(history.allDoses().filter { $0.units != 3 } == before)
        #expect(importAgain(later, into: history).news.isEmpty)
        #expect(history.allDoses().count == 3)
    }

    @Test func equalDosesAtTheSameSecondOrMinutesApartAllCount() {
        let history = InMemoryHistoryStore()
        let log = reading([(50, 4), (50, 4), (55, 4)])
        importFirst(log, into: history)
        importAgain(log, into: history)
        #expect(counted(history) == [4, 4, 4])
    }

    @Test func twoPensNeverShareADose() {
        let history = InMemoryHistoryStore()
        importFirst(reading([(50, 10)]), into: history)
        importFirst(reading([(50, 10)], serial: "TEST02"), into: history, kind: .basal)
        importFirst(reading([(50, 10)], serial: "TEST03"), into: history)
        #expect(history.allDoses().count == 3)
        #expect(insulinTotals(history.doses(in: date(100)...now)) == InsulinTotals(bolus: 20, basal: 10))
        #expect(history.pens().map(\.serial) == ["TEST01", "TEST02", "TEST03"])
    }

    @Test func olderEntriesThanTheChosenPeriodStayBehindForGood() {
        let history = InMemoryHistoryStore()
        let log = reading([(60, 4), (3 * 1440, 5)])
        importFirst(log, into: history, days: 1)
        importAgain(log, into: history)
        #expect(counted(history) == [4])
    }

    // MARK: Interrupted reads

    @Test func anInterruptedScanKeepsWhatItGotAndTheNextFillsTheGap() throws {
        let history = InMemoryHistoryStore()
        importFirst(reading([(60, 4)]), into: history)
        let through = try #require(history.pen(serial: "TEST01")?.completeThrough)
        let later = now.addingTimeInterval(5 * 86400)
        let laterClock = clock + 5 * 86400
        importAgain(reading([(10, 7)], at: later, clock: laterClock, isComplete: false), into: history)
        var stored = try #require(history.pen(serial: "TEST01"))
        #expect(stored.completeThrough == through)
        #expect(stored.lastReadWasIncomplete)
        #expect(penTimeNeeded(clock: laterClock, pen: stored) == through - 86400)
        importAgain(reading([(10, 7), (2880, 5)], at: later, clock: laterClock), into: history)
        stored = try #require(history.pen(serial: "TEST01"))
        #expect(!stored.lastReadWasIncomplete)
        #expect(stored.completeThrough == laterClock)
        #expect(history.doses(in: date(100)...later).map(\.units) == [4, 5, 7])
    }

    // MARK: Clock

    @Test func aDriftedClockAsksBeforeImporting() {
        let history = InMemoryHistoryStore()
        importFirst(reading([(60, 4)]), into: history)
        let known = history.pen(serial: "TEST01")!
        let later = now.addingTimeInterval(86400)
        #expect(!history.penImport(of: reading([], at: later, clock: clock + 86400 - 100), pen: known).needsReview)
        let plan = history.penImport(of: reading([], at: later, clock: clock + 86400 - 600), pen: known)
        #expect(plan.warnings == [.clockDrift(seconds: -600)])
        #expect(plan.needsReview)
    }

    @Test func aClockThatStartedOverAsksAndSharesNoIdentity() {
        let history = InMemoryHistoryStore()
        importFirst(reading([(60, 4)]), into: history)
        let known = history.pen(serial: "TEST01")!
        #expect(penTimeNeeded(clock: 5000, pen: known) == 0)
        let plan = history.penImport(of: reading([(30, 4)], at: now.addingTimeInterval(86400), clock: 5000), pen: known)
        #expect(plan.warnings == [.clockStartedOver])
        #expect(plan.needsReview && plan.rows.allSatisfy(\.isNew))
        history.commit(plan)
        #expect(history.allDoses().count == 2)
        #expect(history.pen(serial: "TEST01")?.epoch == 1)
    }

    // MARK: Priming

    @Test(arguments: [
        ([(9.9, 10), (10, 2)], [nil, .priming]),
        ([(9.7, 10), (9.8, 2), (10, 2)], [nil, .priming, .priming]),
        ([(9.7, 1), (10, 2)], [nil, .priming]),
        ([(9.7, 0.5), (10, 2)], [nil, .priming]),
        ([(9.7, 2), (10, 2)], [nil, .priming]),
        ([(9.4, 1), (9.7, 2), (10, 2)], [nil, .priming, .priming]),
        ([(9.4, 2), (9.7, 5), (10, 5)], [nil, .unsure, .unsure]),
        ([(9.4, 5), (9.7, 5), (10, 2)], [nil, .unsure, .priming]),
        ([(9.9, 10), (10, 2.5)], [nil, .unsure]),
        ([(10, 2)], [nil]),
        ([(8, 6), (10, 2)], [nil, .priming]),
        ([(7, 6), (10, 2)], [nil, .unsure]),
        ([(7, 1), (10, 2)], [nil, .unsure]),
        ([(5, 2), (8, 2), (8.3, 5)], [nil, .unsure, .unsure]),
        ([(0, 6), (10, 2)], [nil, .unsure]),
        ([(0, 6), (10.1, 2)], [nil, nil]),
        ([(7, 6), (10, 2.5)], [nil, nil]),
        ([(9.7, 4), (9.8, 2), (9.9, 8), (10, 2)], [nil, .priming, .unsure, .priming]),
    ] as [([(Double, Double)], [PenDoseInfo.Mark?])]) func primingShotsAreRecognised(log: [(Double, Double)], marks: [PenDoseInfo.Mark?]) {
        #expect(primingMarks(reading(log).entries) == marks)
    }

    @Test func primingShotsAreLeftOutAndTheUsersChoiceSticks() throws {
        let history = InMemoryHistoryStore()
        let log = reading([(9.9, 10), (10, 2)])
        let plan = importFirst(log, into: history)
        #expect(plan.rows.map(\.dose.isLeftOut) == [false, true])
        #expect(counted(history) == [10])
        let priming = try #require(plan.rows.last)
        history.setLeftOut(false, scannedDoseId: priming.id)
        #expect(counted(history) == [2, 10])
        #expect(importAgain(log, into: history).news.isEmpty)
        #expect(counted(history) == [2, 10])
        history.setLeftOut(true, scannedDoseId: plan.rows[0].id)
        importAgain(log, into: history)
        #expect(counted(history) == [2])
        #expect(history.allDoses().count == 2)
    }

    @Test func aShotScannedBeforeItsDoseIsLeftOutOnceTheDoseFollows() {
        let history = InMemoryHistoryStore()
        importFirst(reading([(0.2, 2)]), into: history)
        #expect(counted(history) == [2])
        let plan = importAgain(reading([(0.5, 8), (1.2, 2)], at: now.addingTimeInterval(60), clock: clock + 60), into: history)
        #expect(plan.news.count == 2 && plan.news[1].isChanged)
        #expect(history.doses(in: date(10)...now.addingTimeInterval(60)).map(\.units) == [8])
    }

    @Test func aPrimingSizedDoseAlsoEnteredByHandCounts() {
        let history = InMemoryHistoryStore()
        history.append(doses: [manual(2, 9)])
        let plan = importFirst(reading([(9.9, 10), (10, 2)]), into: history)
        #expect(plan.rows[1].dose.pen?.mark == .primingButEntered)
        #expect(plan.rows[1].dose.pen?.needsCheck == true)
        #expect(counted(history) == [2, 10])
    }

    @Test(arguments: [0.0, 6, 19]) func anEntryByHandBelongsToTheLastOfTwoEqualShots(minutesLater: Double) {
        let history = InMemoryHistoryStore()
        history.append(doses: [manual(2, 29.7 - minutesLater)])
        let log = reading([(29.7, 2), (30, 2)])
        let plan = importFirst(log, into: history)
        #expect(plan.rows.map(\.dose.pen?.mark) == [nil, .priming])
        #expect(plan.rows.map(\.copy) == [.enteredByHand, nil])
        #expect(counted(history) == [2])
        #expect(importAgain(log, into: history).news.isEmpty)
        #expect(counted(history) == [2])
    }

    @Test func twoEntriesByHandForTwoEqualShotsCountBothOnce() {
        let history = InMemoryHistoryStore()
        history.append(doses: [manual(2, 29), manual(2, 28)])
        let plan = importFirst(reading([(29.7, 2), (30, 2)]), into: history)
        #expect(plan.rows.map(\.dose.pen?.mark) == [nil, .primingButEntered])
        #expect(counted(history) == [2, 2])
    }

    @Test func anEntryByHandForASmallDoseLeavesItsPrimingShotOut() {
        let history = InMemoryHistoryStore()
        history.append(doses: [manual(1, 29)])
        importFirst(reading([(29.7, 1), (30, 2)]), into: history)
        #expect(counted(history) == [1])
    }

    /// Glooko's copy may sit closer to the priming shot once the pen's clock has drifted.
    @Test(arguments: [true, false]) func glookosOnlyCopyBelongsToTheLastOfTwoEqualShots(isFromPen: Bool) {
        let history = InMemoryHistoryStore()
        history.append(doses: [glooko(4, 200), glooko(2, 30, pen: isFromPen), glooko(3, 5)])
        let plan = importFirst(reading([(5, 3), (29.7, 2), (30, 2), (200, 4)]), into: history)
        #expect(plan.rows[1].copy == (isFromPen ? .penDoseInGlooko : .typedIntoGlooko))
        #expect(plan.rows[2].copy == nil)
        #expect(plan.rows[2].dose.pen?.mark == .priming)
        if isFromPen { #expect(plan.rows[1].dose.pen?.mark == nil && !plan.needsReviewWithDefaultInsulin) }
        #expect(counted(history) == [4, 2, 3])
    }

    @Test func anUnsureShotCountsAndIsAskedAboutWithoutHoldingTheImportBack() throws {
        let history = InMemoryHistoryStore()
        history.append(doses: [glooko(4, 200), glooko(2, 29.4), glooko(3, 5)])
        let log = reading([(5, 3), (29.4, 2), (29.7, 5), (30, 5), (200, 4)])
        let plan = importFirst(log, into: history)
        #expect(plan.rows.map(\.dose.pen?.mark) == [nil, nil, .unsureNotInGlooko, .unsureNotInGlooko, nil])
        #expect(!plan.needsReviewWithDefaultInsulin)
        #expect(counted(history) == [4, 5, 5, 2, 3])
        let questions = penQuestions(in: history.allDoses())
        #expect(questions.map(\.nextUnits) == [2, 5] && questions.map(\.nextAfter) == [18, 18])
        #expect(questions.filter { !$0.isMissingInGlooko }.isEmpty)
        // Asked again until answered, but nothing changes by itself.
        #expect(importAgain(log, into: history).news.isEmpty)
        #expect(penQuestions(in: history.allDoses()).count == 2)

        history.setLeftOut(false, scannedDoseId: questions[0].id)
        history.setLeftOut(true, scannedDoseId: questions[1].id)
        #expect(importAgain(log, into: history).news.isEmpty)
        #expect(penQuestions(in: history.allDoses()).isEmpty)
        #expect(penQuestions(in: history.allDoses(), asked: Set(questions.map(\.id))).map(\.id) == questions.map(\.id))
        #expect(counted(history) == [4, 5, 2, 3])
    }

    @Test func aLaterScanAsksAboutAShotTheNextOneFollowedMinutesAfter() {
        let history = InMemoryHistoryStore()
        importFirst(reading([(0.2, 2)]), into: history)
        #expect(penQuestions(in: history.allDoses()).isEmpty)
        let plan = importAgain(reading([(0.5, 6), (9.2, 2)], at: now.addingTimeInterval(540), clock: clock + 540), into: history)
        #expect(!plan.needsReview && plan.news.count == 2)
        #expect(penQuestions(in: history.allDoses()).map(\.dose.units) == [2])
        // Reaches back far enough to see the pair again.
        #expect(penTimeNeeded(clock: clock + 600, pen: history.pen(serial: "TEST01")) <= clock - unsureGap)
    }

    @Test func anAnswerSurvivesAnUnansweredCopyFromAnotherPhone() throws {
        let history = InMemoryHistoryStore()
        importFirst(reading([(29.7, 5), (30, 5)]), into: history)
        let open = try #require(penQuestions(in: history.allDoses()).first?.dose)
        let answered = try #require(history.setLeftOut(true, scannedDoseId: open.id))
        #expect(mergedPenDose(local: answered, remote: open) == answered)
        #expect(mergedPenDose(local: open, remote: answered) == answered)
    }

    @Test func aMarkFromAnotherVersionDoesNotCostTheDose() throws {
        let info = PenDoseInfo(serial: "TEST01", penTime: 5, isLeftOut: true, mark: .priming)
        let text = String(decoding: try JSONEncoder().encode(info), as: UTF8.self).replacingOccurrences(of: "\"priming\"", with: "\"later\"")
        let read = try JSONDecoder().decode(PenDoseInfo.self, from: Data(text.utf8))
        #expect(read == PenDoseInfo(serial: "TEST01", penTime: 5, isLeftOut: true))
    }

    @Test func choicesInTheReviewAreSaved() {
        let history = InMemoryHistoryStore()
        let log = reading([(9.9, 10), (10, 2)])
        var plan = history.penImport(of: log, pen: pen(log), isFirstScan: true)
        plan.setLeftOut(false, id: plan.rows[1].id)
        history.commit(plan)
        #expect(counted(history) == [2, 10])
        #expect(history.allDoses().filter { $0.pen!.isDecidedByUser }.count == 1)
    }

    // MARK: Matching what is already here

    @Test func theFirstScanShowsWhatIsAlreadyHere() {
        let history = InMemoryHistoryStore()
        history.append(doses: [glooko(4, 61), glooko(6, 500), manual(3, 25), glooko(5, 200, pen: false)])
        let plan = importFirst(reading([(20, 3), (60, 4), (200, 5), (300, 7), (500, 6)]), into: history)
        #expect(plan.rows.map(\.copy) == [.enteredByHand, .penDoseInGlooko, .typedIntoGlooko, nil, .penDoseInGlooko])
        #expect(plan.rows[3].dose.pen?.mark == .notInGlooko)
        #expect(counted(history) == [6, 7, 5, 4, 3])
    }

    @Test func aPenSetToTheWrongInsulinIsPointedOut() {
        let history = InMemoryHistoryStore()
        history.append(doses: [glooko(10, 60, kind: .basal), glooko(12, 1500, kind: .basal)])
        let log = reading([(60, 10), (1500, 12)])
        #expect(history.penImport(of: log, pen: pen(log), isFirstScan: true).warnings == [.otherKindInGlooko(count: 2)])
        #expect(history.penImport(of: log, pen: pen(log), isFirstScan: true).needsReviewWithDefaultInsulin)
        #expect(history.penImport(of: log, pen: pen(log, kind: .basal), isFirstScan: true).warnings.isEmpty)
    }

    @Test func changingAPenCanChangeItsDosesToo() {
        let history = InMemoryHistoryStore()
        importFirst(reading([(60, 10)]), into: history)
        history.update(pen: history.pens()[0], name: "Night", kind: .basal, insulinName: "Tresiba", includingDoses: false)
        #expect(history.allDoses().map(\.kind) == [.bolus])
        history.update(pen: history.pens()[0], name: "Night", kind: .basal, insulinName: "Tresiba", includingDoses: true)
        #expect(history.allDoses().map(\.kind) == [.basal])
        #expect(history.allDoses().map(\.deviceName) == ["Night"])
        #expect(history.allDoses().count == 1)
    }

    @Test func scannedDosesAndPensSurviveOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = FileHistoryStore(directory: directory)
        importFirst(reading([(9.9, 10.5), (10, 2)]), into: history)
        let reopened = FileHistoryStore(directory: directory)
        #expect(reopened.allDoses() == history.allDoses())
        #expect(reopened.pens() == history.pens())
        #expect(counted(reopened) == [10.5])
        #expect(importAgain(reading([(9.9, 10.5), (10, 2)]), into: reopened).news.isEmpty)
    }
}

/// Every copy one injection can have, in every order of arrival.
struct ScannedDoseReconciliationTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func scanned(_ units: Double, _ minutes: Double, leftOut: Bool = false, serial: String = "TEST01") -> InsulinDose {
        .scanned(
            kind: .bolus, units: units, timestamp: t0.addingTimeInterval(minutes * 60), insulinName: "Fiasp", deviceName: "Pen",
            pen: PenDoseInfo(serial: serial, penTime: 1_000_000 + Int(minutes * 60), isLeftOut: leftOut)
        )
    }

    private func glooko(_ units: Double, _ minutes: Double, pen: Bool) -> InsulinDose {
        InsulinDose(kind: .bolus, units: units, timestamp: t0.addingTimeInterval(minutes * 60), insulinName: "Fiasp", deviceName: pen ? "NovoPen" : nil)
    }

    private func manual(_ units: Double, _ minutes: Double) -> InsulinDose {
        .manual(kind: .bolus, units: units, timestamp: t0.addingTimeInterval(minutes * 60), insulinName: nil)
    }

    private func permutations(_ doses: [InsulinDose]) -> [[InsulinDose]] {
        guard let first = doses.first else { return [[]] }
        return permutations(Array(doses.dropFirst())).flatMap { rest in
            (0...rest.count).map { index in
                var copy = rest
                copy.insert(first, at: index)
                return copy
            }
        }
    }

    @Test func oneInjectionCountsOnceWhateverArrivesInWhateverOrder() {
        let scan = scanned(4, 0)
        let entered = manual(4, 7)
        let penCopy = glooko(4, 1, pen: true)
        // The Sync Server's copies of the manual Dose and of the scanned one.
        let manualEcho = glooko(4, 7, pen: false)
        let scanEcho = InsulinDose(kind: .bolus, units: 4, timestamp: t0, insulinName: nil, deviceName: nil)
        let echoes: Set<GlookoEcho> = [GlookoEcho(kind: .bolus, t: Int(entered.timestamp.timeIntervalSince1970), units: 4)]
        for order in permutations([scan, entered, penCopy, manualEcho, scanEcho]) {
            let history = InMemoryHistoryStore()
            history.setGlookoEchoes(echoes)
            for (index, dose) in order.enumerated() {
                history.append(doses: [dose])
                let counted = history.doses(in: t0.addingTimeInterval(-3600)...t0.addingTimeInterval(3600))
                let arrived = order.prefix(index + 1)
                if arrived.contains(scan) {
                    #expect(counted == [scan])
                } else {
                    // Without a scan, and before the server says which entry is its own, Glooko's two kinds of entry stand apart as before.
                    let expected = arrived.contains(entered) || arrived.contains(penCopy) || arrived.contains(scanEcho) ? 1 : 0
                    #expect(counted.count >= expected)
                }
            }
        }
    }

    @Test func aLeftOutEntryDoesNotComeBackThroughGlookoOrItsEcho() {
        for order in permutations([scanned(2, 0, leftOut: true), glooko(2, 1, pen: true), glooko(2, 0.5, pen: false)]) {
            #expect(reconcileDoses(order).isEmpty)
        }
        // A Dose the user entered by hand still counts.
        let entered = manual(2, 5)
        #expect(reconcileDoses([scanned(2, 0, leftOut: true), entered]) == [entered])
    }

    @Test func equalDosesMinutesApartKeepTheirOwnPartnersWhenTheClockDrifted() {
        let scans = [scanned(4, 0), scanned(4, 5)]
        #expect(reconcileDoses(scans + [glooko(4, 4, pen: true), glooko(4, 9, pen: true)]) == scans)
        #expect(reconcileDoses(scans + [glooko(4, -4, pen: true), glooko(4, 1, pen: true)]) == scans)
    }

    @Test func aGlookoDoseWithoutAPartnerStillCounts() {
        let scan = scanned(4, 0)
        #expect(reconcileDoses([scan, glooko(4, 11, pen: true)]).count == 2)
        #expect(reconcileDoses([scan, glooko(4.5, 0, pen: true)]).count == 2)
        #expect(reconcileDoses([scan, glooko(4, 1, pen: true), glooko(4, 3, pen: true)]).count == 2)
        #expect(reconcileDoses([scan, manual(4, 2), manual(4, 6)]).count == 2)
    }

    @Test func aPartnerJustOutsideTheIntervalStillCounts() {
        let history = InMemoryHistoryStore()
        history.append(doses: [scanned(4, 0), glooko(4, 3, pen: true)])
        #expect(history.doses(in: t0.addingTimeInterval(60)...t0.addingTimeInterval(600)).isEmpty)
    }

    @Test func theHourDSTRepeatsDoesNotSplitADose() {
        let zone = TimeZone(identifier: "Europe/Oslo")!
        // 02:30 the second time, on 25 October 2026; Glooko gives it back as the first.
        let second = Date(timeIntervalSince1970: 1_792_891_800)
        let scan = InsulinDose.scanned(kind: .bolus, units: 4, timestamp: second, insulinName: nil, deviceName: "Pen", pen: PenDoseInfo(serial: "TEST01", penTime: 1))
        let copy = InsulinDose(kind: .bolus, units: 4, timestamp: second.addingTimeInterval(-3600), insulinName: nil, deviceName: "NovoPen")
        #expect(zone.secondsFromGMT(for: second) != zone.secondsFromGMT(for: copy.timestamp))
        #expect(reconcileDoses([scan, copy], glookoTimeZone: zone) == [scan])
        #expect(reconcileDoses([scan, copy]).count == 2)
    }

    @Test func aDoseFromBeforePensHasTheSameRecordAsEver() throws {
        let text = String(decoding: try JSONEncoder().encode(glooko(4, 0, pen: true)), as: UTF8.self)
        #expect(!text.contains("pen\""))
        let scan = scanned(4.5, 0, leftOut: true)
        #expect(try JSONDecoder().decode(InsulinDose.self, from: JSONEncoder().encode(scan)) == scan)
    }
}
