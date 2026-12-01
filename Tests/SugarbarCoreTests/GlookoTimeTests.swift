import Foundation
import Testing

@testable import SugarbarCore

private let oslo = TimeZone(identifier: "Europe/Oslo")!
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
private let pen = "Novo Nordisk NovoPen® 6/Echo Plus"

private func instant(_ iso: String) -> Date {
    try! Date.ISO8601FormatStyle().parse(iso)
}

/// How the apps read a Glooko time before: the wall-clock value taken as UTC to look up the offset.
private func readBefore(_ wallClock: String, in zone: TimeZone) -> Date {
    let asUTC = try! Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(wallClock)
    return asUTC.addingTimeInterval(-Double(zone.secondsFromGMT(for: asUTC)))
}

private struct GlookoEntry {
    let kind: InsulinKind
    let wallClock: String
    let units: Double
    var deviceName: String? = pen

    var json: String {
        let device = deviceName.map { #""\#($0)""# } ?? "null"
        return #"{ "name": "Insulin", "timestamp": "\#(wallClock)", "value": \#(units), "deviceName": \#(device) }"#
    }

    func stored(at timestamp: Date) -> InsulinDose {
        InsulinDose(kind: kind, units: units, timestamp: timestamp, insulinName: "Insulin", deviceName: deviceName)
    }
}

private func graphJSON(_ entries: [GlookoEntry]) -> String {
    let series = { (kind: InsulinKind) in entries.filter { $0.kind == kind }.map(\.json).joined(separator: ",") }
    return #"{ "series": { "gkInsulinBolus": [\#(series(.bolus))], "gkInsulinBasal": [\#(series(.basal))] } }"#
}

@Suite struct GlookoTimeTests {
    @Test(arguments: [
        ("2026-03-29T01:30:00.000Z", "2026-03-29T00:30:00Z"),
        ("2026-03-29T03:30:00.000Z", "2026-03-29T01:30:00Z"),
        ("2026-10-25T01:30:00.000Z", "2026-10-24T23:30:00Z"),
        ("2026-10-25T03:30:00.000Z", "2026-10-25T02:30:00Z"),
    ])
    func osloWallClockKeepsTheOffsetInForceEitherSideOfADaylightSavingChange(wallClock: String, utc: String) {
        let clock = GlookoWallClock(timeZone: oslo)
        #expect(clock.parse(wallClock) == instant(utc))
        #expect(clock.format(instant(utc)) == wallClock)
    }

    @Test func aTimeAwayFromADaylightSavingChangeIsTheExactInstantItWasBefore() {
        let wallClock = "2026-07-01T12:00:00.123Z"
        #expect(GlookoWallClock(timeZone: oslo).parse(wallClock) == readBefore(wallClock, in: oslo))
    }

    @Test func aDeviceKeepsItsHomeZoneWhenItTravels() {
        let store = InMemoryHistoryStore()
        #expect(store.glookoTimeZone(current: oslo) == oslo)
        #expect(store.glookoTimeZone(current: tokyo) == oslo)
    }

    @Test func theServersCopyOfADoseInTheRepeatedHourNeverCountsTwice() throws {
        let store = InMemoryHistoryStore()
        store.updateGlookoZones { $0.home = oslo.identifier }
        // 02:30 for the second time, after the clocks went back.
        let taken = instant("2026-10-25T01:30:00Z")
        let entered = InsulinDose.manual(kind: .bolus, units: 4, timestamp: taken, insulinName: nil)
        store.setGlookoEchoes([GlookoEcho(kind: .bolus, t: Int(taken.timeIntervalSince1970), units: 4)])
        let echoed = GlookoEntry(kind: .bolus, wallClock: GlookoWallClock(timeZone: oslo).format(taken), units: 4, deviceName: nil)
        store.append(doses: [entered])
        store.append(doses: try decodeGlookoHistory(Data(graphJSON([echoed]).utf8), timeZone: oslo).doses)

        #expect(store.doses(in: taken.addingTimeInterval(-86400)...taken.addingTimeInterval(86400)) == [entered])
    }

    @Test func dosesStoredUnderTheOldReadingAreReplacedOnceAndTheRestKeepTheirIds() async throws {
        let now = instant("2026-10-26T11:00:00Z")
        let inTheChangedHour = GlookoEntry(kind: .bolus, wallClock: "2026-10-25T01:30:00.000Z", units: 2)
        let whileAbroad = GlookoEntry(kind: .bolus, wallClock: "2026-10-26T11:30:00.000Z", units: 4)
        let ordinary = GlookoEntry(kind: .basal, wallClock: "2026-10-20T08:00:00.000Z", units: 9)
        let oldCopies = [
            inTheChangedHour.stored(at: readBefore(inTheChangedHour.wallClock, in: oslo)),
            whileAbroad.stored(at: readBefore(whileAbroad.wallClock, in: losAngeles)),
        ]
        let untouched = ordinary.stored(at: readBefore(ordinary.wallClock, in: oslo))
        let store = InMemoryHistoryStore()
        store.append(doses: oldCopies + [untouched])
        store.setGlookoCursor(now.addingTimeInterval(-3600))
        store.setLastGlookoReread(now.addingTimeInterval(-3600))
        store.updateGlookoZones { $0.bridge = oslo.identifier }

        let transport = FakeTransport()
        await transport.stub(host: "my.glooko.com", path: "/users/sign_in", json: #"<meta name="csrf-token" content="tok-1" />"#)
        await transport.stub(
            host: "my.glooko.com", path: "/users/sign_in",
            json: #"<script>window.patient = "p"; cfg = { apiUrl: 'https://eu.api.glooko.com' };</script>"#,
            url: URL(string: "https://eu.my.glooko.com/dashboard")
        )
        let response = graphJSON([inTheChangedHour, whileAbroad, ordinary])
        await transport.stub(host: "eu.api.glooko.com", path: "/api/v3/graph/data", json: response)
        let client = GlookoClient(transport: transport)
        let credentials = Credentials(email: "a@b.no", password: "pw")

        try await syncGlookoHistory(client: client, store: store, credentials: credentials, now: now)

        #expect(store.allDoses() == (try decodeGlookoHistory(Data(response.utf8), timeZone: oslo).doses))
        #expect(store.allDoses().map(\.timestamp) == [instant("2026-10-20T06:00:00Z"), instant("2026-10-24T23:30:00Z"), instant("2026-10-26T10:30:00Z")])
        #expect(Set(store.doseDeletions().map(\.id)) == Set(oldCopies.map(\.id)))
        #expect(store.allDoses().contains(untouched))

        let afterTheFullRead = await transport.requestCount(host: "eu.api.glooko.com", path: "/api/v3/graph/data")
        try await syncGlookoHistory(client: client, store: store, credentials: credentials, now: now.addingTimeInterval(300))
        #expect(await transport.requestCount(host: "eu.api.glooko.com", path: "/api/v3/graph/data") == afterTheFullRead + 1)
    }
}

@MainActor
@Suite struct GlookoZoneSyncTests {
    private let clock = TestClock(instant("2026-10-26T11:00:00Z"))
    private let server = FakeSyncServer()

    @Test func aDeviceInAnotherZoneReadsGlookoInTheBridgesZoneAndGetsTheSameDoses() async throws {
        let mac = SimulatedDevice(server: server, clock: clock)
        let phone = SimulatedDevice(server: server, clock: clock)
        mac.history.updateGlookoZones { $0.home = oslo.identifier }
        mac.engine.setGlookoSending(true)
        try await mac.sync()
        try await phone.sync()

        let response = Data(graphJSON([GlookoEntry(kind: .bolus, wallClock: "2026-10-26T11:30:00.000Z", units: 4)]).utf8)
        let onThePhone = try decodeGlookoHistory(response, timeZone: phone.history.glookoTimeZone(current: tokyo)).doses
        let onTheMac = try decodeGlookoHistory(response, timeZone: mac.history.glookoTimeZone(current: oslo)).doses

        #expect(onThePhone.map(\.id) == onTheMac.map(\.id))
        #expect(onThePhone.map(\.timestamp) == [instant("2026-10-26T10:30:00Z")])
    }
}
