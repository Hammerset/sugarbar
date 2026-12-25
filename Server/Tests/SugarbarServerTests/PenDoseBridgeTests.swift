import Foundation
import HummingbirdTesting
import SugarbarCore
import Testing
@testable import SugarbarServer

private typealias JSON = SugarbarServer.JSONValue

private func scanned(_ units: Double, at date: Date, kind: InsulinKind = .bolus, leftOut: Bool = false, mark: PenDoseInfo.Mark? = nil, answered: Bool = false) -> InsulinDose {
    .scanned(
        kind: kind, units: units, timestamp: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded()), insulinName: "Fiasp", deviceName: "Pen",
        pen: PenDoseInfo(serial: "TEST01", penTime: Int(date.timeIntervalSince1970) - 1_700_000_000, isLeftOut: leftOut, mark: mark, decidedAt: answered ? date : nil)
    )
}

private func change(_ dose: InsulinDose, updated: Date) throws -> Change {
    Change(kind: "penDose", id: dose.id, updatedAt: Timestamps.format(updated), payload: try JSON(encoding: dose))
}

private func guid(_ dose: InsulinDose) -> String { GlookoItems.guid(for: "penDose", id: dose.id) }
private func guid(_ entry: UUID) -> String { GlookoItems.guid(for: "manualDose", id: "manual-\(entry.uuidString)") }

private extension FakeGlooko {
    var liveGuids: Set<String> { Set(liveInsulins.compactMap { $0["guid"]?.stringValue }) }
}

/// Glooko must end up with each injection once, whichever way and order its copies arrive.
@Suite(.serialized) struct PenDoseBridgeTests {
    @Test func aScannedDoseGoesToGlookoOnceAndFollowsTheUsersChoice() async throws {
        let fake = FakeGlooko()
        let clock = TestClock()
        try await withBridge(fake, clock: clock) { run, account, client in
            let taken = clock.now.addingTimeInterval(-1800)
            let dose = scanned(4.5, at: taken), priming = scanned(2, at: taken.addingTimeInterval(-10), leftOut: true)
            _ = try await client.sync(token: account.token, changes: [try change(dose, updated: clock.now), try change(priming, updated: clock.now)])
            for _ in 0..<3 { try await run(); clock.advance(60) }
            #expect(await fake.liveGuids == [guid(dose)])
            #expect(await fake.puts == 1)
            let entry = await fake.insulins[guid(dose)]
            #expect(entry?["value"]?.doubleValue == 4.5)
            #expect(entry?["timestamp"] == .string(oslo.format(dose.timestamp)))
            #expect(entry?["deviceDelivered"] == .bool(false))
            let status = try await client.status("penDose", dose.id, token: account.token)
            #expect(status?["state"] == .string("sent"))
            #expect(status?["echoes"] == nil)

            _ = try await client.sync(token: account.token, changes: [try change(scanned(4.5, at: taken, leftOut: true), updated: clock.now)])
            try await run()
            #expect(await fake.liveGuids.isEmpty)
            clock.advance(60)
            _ = try await client.sync(token: account.token, changes: [try change(dose, updated: clock.now)])
            try await run()
            #expect(await fake.liveGuids == [guid(dose)])
        }
    }

    @Test func aPenAlreadyReadByGlookoSendsNothing() async throws {
        let fake = FakeGlooko()
        let clock = TestClock(Date().addingTimeInterval(-13 * 86400))
        try await withBridge(fake, clock: clock) { run, account, client in
            clock.advance(12 * 86400)
            let old = clock.now.addingTimeInterval(-10 * 86400), recent = clock.now.addingTimeInterval(-600)
            await fake.configure { $0.penDoses = [("bolus", oslo.format(old.addingTimeInterval(200)), 6), ("bolus", oslo.format(recent), 4)] }
            let doses = [scanned(6, at: old), scanned(4, at: recent), scanned(6, at: old.addingTimeInterval(7200))]
            _ = try await client.sync(token: account.token, changes: try doses.map { try change($0, updated: clock.now) })
            try await run()
            // The one Glooko lacks is sent, however old.
            #expect(await fake.liveGuids == [guid(doses[2])])
            #expect(await fake.puts == 1)
            #expect(try await client.status("penDose", doses[0].id, token: account.token)?["state"] == .string("removed"))
        }
    }

    @Test func readingThePenWithGlookoWeeksLaterRemovesEveryCopy() async throws {
        let fake = FakeGlooko()
        let clock = TestClock(Date().addingTimeInterval(-21 * 86400))
        try await withBridge(fake, clock: clock) { run, account, client in
            let first = scanned(4, at: clock.now.addingTimeInterval(-600))
            _ = try await client.sync(token: account.token, changes: [try change(first, updated: clock.now)])
            try await run()
            clock.advance(20 * 86400)
            let last = scanned(5, at: clock.now.addingTimeInterval(-600)), after = scanned(7, at: clock.now.addingTimeInterval(-60))
            _ = try await client.sync(token: account.token, changes: [try change(last, updated: clock.now), try change(after, updated: clock.now)])
            try await run()
            #expect(await fake.liveGuids.count == 3)
            await fake.configure { $0.penDoses = [("bolus", oslo.format(first.timestamp), 4), ("bolus", oslo.format(last.timestamp), 5)] }
            clock.advance(300)
            try await run()
            #expect(await fake.liveGuids == [guid(after)])
        }
    }

    /// M entered by hand, S scanned, G read from the pen by the Glooko app, T typed into the Glooko app.
    @Test(arguments: ["MSG", "MGS", "SMG", "SGM", "GMS", "GSM", "MST", "MTS", "SMT", "STM", "TMS", "TSM"])
    func oneInjectionEndsUpInGlookoOnce(order: String) async throws {
        let fake = FakeGlooko()
        let clock = TestClock()
        try await withBridge(fake, clock: clock) { run, account, client in
            let taken = clock.now.addingTimeInterval(-1800)
            let entry = UUID()
            for (index, step) in order.enumerated() {
                switch step {
                case "M": _ = try await client.sync(token: account.token, changes: [manualDose(entry, kind: "bolus", units: 4, at: taken.addingTimeInterval(400), updated: clock.now)])
                case "S": _ = try await client.sync(token: account.token, changes: [try change(scanned(4, at: taken), updated: clock.now)])
                case "G": await fake.configure { $0.penDoses = [("bolus", oslo.format(taken.addingTimeInterval(70)), 4)] }
                default: await fake.addAppInsulin(guid: "APP", kind: "bolus", timestamp: oslo.format(taken.addingTimeInterval(300)), units: 4)
                }
                for _ in 0..<2 {
                    try await run()
                    clock.advance(60)
                    let inGlooko = await fake.liveInsulins.count + (await fake.penDoses.count)
                    #expect(inGlooko == 1, "after \(order.prefix(index + 1))")
                }
            }
            // The apps, reading all of it back, count it once too.
            let utc = LocalClock(timeZone: .gmt)
            let listed = try await client.tool(token: account.token, "get_doses", [
                "from": .string(utc.iso(taken.addingTimeInterval(-3600))), "to": .string(utc.iso(clock.now)),
            ])
            #expect(listed.contains("Counted totals: bolus 4 u"), "\(listed)")
        }
    }

    @Test(arguments: [PenDoseInfo.Mark.unsure, .unsureNotInGlooko])
    func anUnansweredShotWaitsForTheUsersAnswer(mark: PenDoseInfo.Mark) async throws {
        let fake = FakeGlooko()
        let clock = TestClock(Date().addingTimeInterval(-7200))
        try await withBridge(fake, clock: clock) { run, account, client in
            let taken = clock.now.addingTimeInterval(-1800)
            let first = taken.addingTimeInterval(-600), second = taken.addingTimeInterval(-300)
            let last = scanned(3, at: taken)
            _ = try await client.sync(token: account.token, changes: try [scanned(5, at: first, mark: mark), scanned(2, at: second, mark: mark), last].map { try change($0, updated: clock.now) })
            for _ in 0..<3 { try await run(); clock.advance(400) }
            #expect(await fake.liveGuids == [guid(last)])
            #expect(await fake.puts == 1)
            let utc = LocalClock(timeZone: .gmt)
            let listed = try await client.tool(token: account.token, "get_doses", [
                "from": .string(utc.iso(taken.addingTimeInterval(-3600))), "to": .string(utc.iso(clock.now)),
            ])
            #expect(listed.contains("the user has not answered yet") && listed.contains("Counted totals: bolus 10 u"), "\(listed)")

            _ = try await client.sync(token: account.token, changes: [
                try change(scanned(5, at: first, mark: .user, answered: true), updated: clock.now),
                try change(scanned(2, at: second, leftOut: true, mark: .user, answered: true), updated: clock.now),
            ])
            for _ in 0..<2 { try await run(); clock.advance(400) }
            #expect(await fake.liveGuids == [guid(last), guid(scanned(5, at: first))])
            #expect(await fake.puts == 2)
        }
    }

    /// The next shot can turn up in a later scan, after this one went to Glooko.
    @Test func aSentDoseIsTakenBackWhileTheUserIsAsked() async throws {
        let fake = FakeGlooko()
        let clock = TestClock(Date().addingTimeInterval(-7200))
        try await withBridge(fake, clock: clock) { run, account, client in
            let taken = clock.now.addingTimeInterval(-1800)
            let steps: [(dose: InsulinDose, isInGlooko: Bool)] = [
                (scanned(2, at: taken), true), (scanned(2, at: taken, mark: .unsure), false), (scanned(2, at: taken, mark: .user, answered: true), true),
            ]
            for step in steps {
                _ = try await client.sync(token: account.token, changes: [try change(step.dose, updated: clock.now)])
                for _ in 0..<2 { try await run(); clock.advance(400) }
                #expect(await fake.liveGuids == (step.isInGlooko ? [guid(step.dose)] : []))
            }
        }
    }

    @Test func aDoseEnteredByHandStaysInGlookoWhileItsScanIsUnanswered() async throws {
        let fake = FakeGlooko()
        let clock = TestClock(Date().addingTimeInterval(-7200))
        try await withBridge(fake, clock: clock) { run, account, client in
            let taken = clock.now.addingTimeInterval(-1800)
            let entry = UUID()
            _ = try await client.sync(token: account.token, changes: [
                manualDose(entry, kind: "bolus", units: 2, at: taken.addingTimeInterval(400), updated: clock.now),
                try change(scanned(2, at: taken, mark: .unsure), updated: clock.now),
            ])
            for _ in 0..<2 { try await run(); clock.advance(400) }
            #expect(await fake.liveGuids == [guid(entry)])
            _ = try await client.sync(token: account.token, changes: [try change(scanned(2, at: taken, mark: .user, answered: true), updated: clock.now)])
            for _ in 0..<2 { try await run(); clock.advance(400) }
            #expect(await fake.liveGuids == [guid(scanned(2, at: taken))])
        }
    }

    @Test func leavingOutTheScannedDoseBringsTheManualOneBack() async throws {
        let fake = FakeGlooko()
        let clock = TestClock()
        try await withBridge(fake, clock: clock) { run, account, client in
            let taken = clock.now.addingTimeInterval(-1800)
            let entry = UUID()
            _ = try await client.sync(token: account.token, changes: [
                manualDose(entry, kind: "bolus", units: 4, at: taken.addingTimeInterval(400), updated: clock.now), try change(scanned(4, at: taken), updated: clock.now),
            ])
            try await run()
            #expect(await fake.liveGuids == [guid(scanned(4, at: taken))])
            clock.advance(60)
            _ = try await client.sync(token: account.token, changes: [try change(scanned(4, at: taken, leftOut: true), updated: clock.now)])
            for _ in 0..<2 { try await run(); clock.advance(60) }
            #expect(await fake.liveGuids == [guid(entry)])
        }
    }

    @Test func equalDosesMinutesApartEachKeepOneCopy() async throws {
        let fake = FakeGlooko()
        let clock = TestClock()
        try await withBridge(fake, clock: clock) { run, account, client in
            let taken = clock.now.addingTimeInterval(-3600)
            let doses = [scanned(4, at: taken), scanned(4, at: taken.addingTimeInterval(300))]
            _ = try await client.sync(token: account.token, changes: try doses.map { try change($0, updated: clock.now) })
            for _ in 0..<2 { try await run(); clock.advance(60) }
            #expect(await fake.liveGuids.count == 2)
            // Read by Glooko with the pen's clock four minutes off.
            await fake.configure { $0.penDoses = [("bolus", oslo.format(taken.addingTimeInterval(240)), 4), ("bolus", oslo.format(taken.addingTimeInterval(540)), 4)] }
            for _ in 0..<2 { try await run(); clock.advance(60) }
            #expect(await fake.liveGuids.isEmpty)
        }
    }

    @Test func toolsShowWhatIsLeftOutAndDoNotCountIt() async throws {
        let token = try await createAccount()
        let now = Date()
        try await withServer { client in
            let dose = scanned(6, at: now.addingTimeInterval(-300)), priming = scanned(2, at: now.addingTimeInterval(-310), leftOut: true)
            _ = try await client.sync(token: token, changes: [try change(dose, updated: now), try change(priming, updated: now)])
            let listed = try await client.tool(token: token, "get_doses", [:])
            #expect(listed.contains("bolus 6 u Fiasp — pen, scanned in Sugarbar\n"))
            #expect(listed.contains("not counted") && listed.contains("Counted totals: bolus 6 u"))
            #expect(try await client.tool(token: token, "log_dose", ["kind": .string("bolus"), "units": .int(6)]).hasPrefix("Not logged"))
            #expect(try await client.tool(token: token, "log_dose", ["kind": .string("bolus"), "units": .int(2)]).hasPrefix("Logged"))
            #expect(try await client.tool(token: token, "delete_dose", ["id": .string(dose.id)]).contains("left out in the app"))
        }
    }

    @Test func graphReadsCoverEveryTimeInWeeksAtMost() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let times = (0..<60).map { start.addingTimeInterval(Double($0) * 43200) } + [start.addingTimeInterval(80 * 86400)]
        let windows = GlookoBridge.windows(around: times)
        #expect(times.allSatisfy { time in windows.contains { $0.contains(time.addingTimeInterval(-1200)) && $0.contains(time.addingTimeInterval(1200)) } })
        #expect(windows.allSatisfy { $0.upperBound.timeIntervalSince($0.lowerBound) <= 7.5 * 86400 })
        #expect(windows.count <= 7)
    }
}
