import Foundation
import Testing
@testable import SugarbarCore

struct PenReaderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000.4)

    private func read(_ pen: SyntheticPen, since: Int? = nil) async throws -> PenReading {
        let now = now
        return try await PenReader(transport: pen, now: { now }).read(since: { _, _ in since })
    }

    private func entries(_ count: Int, clock: Int = 1_000_000) -> [SyntheticPen.Entry] {
        (0..<count).map { .init(penTime: clock - 3600 * ($0 + 1), units: 0.5 * Double($0 % 20 + 1)) }
    }

    @Test func aWholeLogArrivesNewestFirstWithHalfUnits() async throws {
        let log = entries(50)
        let reading = try await read(SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: log))
        #expect(reading.isComplete)
        #expect(reading.serial == "TEST01")
        #expect(reading.model == "Novo Nordisk A/S NovoPen")
        #expect(reading.software == "01.00.00")
        #expect(reading.entryCount == 50)
        #expect(reading.rejected.isEmpty)
        #expect(reading.entries == log.map { PenLogEntry(penTime: $0.penTime, units: Double($0.tenths) / 10) })
        #expect(reading.entries.prefix(3).map(\.units) == [0.5, 1, 1.5])
        #expect(reading.date(ofPenTime: reading.entries[0].penTime) == Date(timeIntervalSince1970: 1_800_000_000 - 3600))
    }

    @Test(arguments: [0, 1, 18, 19, 36, 800]) func everyLogLengthIsReadWhole(count: Int) async throws {
        let reading = try await read(SyntheticPen(serial: "TEST01", clock: 1_000_000_000, entries: entries(count, clock: 1_000_000_000)))
        #expect(reading.isComplete)
        #expect(reading.entries.count == count)
    }

    @Test func aLogInSeveralSegmentsIsReadWhole() async throws {
        let reading = try await read(SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: entries(50), segmentSizes: [20, 0, 30]))
        #expect(reading.isComplete)
        #expect(reading.entries.count == 50)
    }

    @Test func losingThePenAnywhereNeverLooksComplete() async throws {
        let log = entries(50)
        let whole = SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: log)
        let all = try await read(whole).entries
        var partial = 0
        for commands in 0..<(await whole.commandCount) {
            do {
                let reading = try await read(SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: log, dropAfter: commands))
                #expect(reading.entries == Array(all.prefix(reading.entries.count)))
                #expect(reading.isComplete == (reading.entries.count == all.count))
                if !reading.entries.isEmpty, !reading.isComplete { partial += 1 }
            } catch {
                #expect(error as? PenReadError == .interrupted)
            }
        }
        #expect(partial > 0)
    }

    @Test func readingStopsOnceItReachesWhatIsAlreadyKnown() async throws {
        let pen = SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: entries(200))
        let reading = try await read(pen, since: 1_000_000 - 3600 * 10)
        #expect(reading.isComplete)
        #expect(reading.entries.count == 18)
        #expect(reading.entryCount == 200)
    }

    /// Index 17 ends the first report, where the reader decides whether to go on.
    @Test(arguments: [
        SyntheticPen.Entry(penTime: 0, units: 0, flags: 0x0800_0001), .init(penTime: 0, units: 99), .init(penTime: 0, units: 4),
        .init(penTime: 2_000_000, units: 4),
    ])
    func anEntryWithAWrongTimeDoesNotEndTheReadEarly(damaged: SyntheticPen.Entry) async throws {
        var log = entries(60)
        log[17] = damaged
        let oldest = 1_000_000 - 3600 * 40
        let reading = try await read(SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: log), since: oldest)
        #expect(reading.isComplete)
        #expect(reading.entries.filter { $0.penTime >= oldest }.count == 39)
    }

    @Test func aLogOutOfOrderIsReadToTheEnd() async throws {
        var log = entries(60)
        log.swapAt(2, 3)
        let reading = try await read(SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: log), since: 999_000)
        #expect(reading.entries.count == 60)
    }

    @Test func badEntriesAreKeptApartWithTheReason() async throws {
        let log: [SyntheticPen.Entry] = [
            .init(penTime: 1_000_500, units: 3), .init(penTime: 999_000, units: 4), .init(penTime: 998_000, units: 4, flags: 0x0800_0001),
            .init(penTime: 997_000, units: 0), .init(penTime: 996_000, units: 99), .init(penTime: 995_000, units: 4.2),
        ]
        let reading = try await read(SyntheticPen(serial: "TEST01", clock: 1_000_000, entries: log))
        #expect(reading.isComplete)
        #expect(reading.entries == [PenLogEntry(penTime: 999_000, units: 4)])
        #expect(reading.rejected.map(\.reason) == [
            .laterThanPenClock, .errorFlag(0x0800_0001), .impossibleAmount(0), .impossibleAmount(99), .impossibleAmount(4.2),
        ])
    }

    @Test func anotherTagIsNotAPen() async {
        await #expect(throws: PenReadError.notAPen) {
            _ = try await self.read(SyntheticPen(serial: "", clock: 0, entries: [], isPen: false))
        }
    }

    @Test func amountsAreDecodedInFull() {
        #expect(PenLogReport.decimal(0xFF00_01A4) == 42)
        #expect(PenLogReport.decimal(0xFF00_0005) == 0.5)
        #expect(PenLogReport.decimal(0x0000_0007) == 7)
        #expect(PenLogReport.decimal(0xFFFF_FFFB) == -0.5)
        #expect(PenLogReport.decimal(0x007F_FFFF) == nil)
    }

    @Test func messagesCutShortThrowInsteadOfCrashing() throws {
        let whole = PenData.confirm(try PenLogReport(.u16(16) + .u32(0) + .u32(0) + .u16(0) + .block([])), invokeId: 3).bytes
        for length in 0..<whole.count {
            #expect(throws: PenWireError.self) { _ = try PenMessage(Array(whole.prefix(length))) }
        }
        let packet = PenPacket(sequence: 5, content: whole).bytes
        #expect(try PenPacket(packet).content == whole)
        for length in 0..<packet.count {
            #expect(throws: PenWireError.self) { _ = try PenPacket(Array(packet.prefix(length))) }
        }
    }
}
