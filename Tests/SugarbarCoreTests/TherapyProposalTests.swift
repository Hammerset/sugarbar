import Foundation
import Testing

@testable import SugarbarCore

@Suite struct TherapyProposalTests {
    private let start = Date(timeIntervalSince1970: 1_795_000_000)
    private let reason = "Repeated lows after meal and correction doses, 8-13 Dec; learned carb ratio 12.9 from 6 meals."

    private var settings: Settings {
        var settings = Settings.default
        settings.therapy = TherapySettings(insulinSensitivity: 3, carbRatio: 12)
        return settings
    }

    private func proposed(_ settings: Settings, carbRatio: Double? = 13, sensitivity: Double? = 3.5) throws -> Settings {
        var updated = settings
        updated.therapyProposal = try TherapyProposal.make(
            carbRatio: carbRatio, insulinSensitivity: sensitivity, reason: reason, against: settings.therapy, at: start
        ).get()
        return updated
    }

    @Test func aProposalRecordsWhatItWasMadeAgainst() throws {
        let proposal = try #require(try proposed(settings).visibleTherapyProposal)
        #expect(proposal.changes == [
            .init(quantity: .carbRatio, current: 12, proposed: 13),
            .init(quantity: .insulinSensitivity, current: 3, proposed: 3.5),
        ])
        #expect(proposal.isPending)
        #expect(proposal.reason == reason)
        #expect(proposal.changeSummary.contains("→"))
    }

    @Test func aValueAlreadyInUseIsLeftOutAndNothingNewIsRefused() throws {
        let proposal = try TherapyProposal.make(carbRatio: 12, insulinSensitivity: 3.5, reason: reason, against: settings.therapy, at: start).get()
        #expect(proposal.changes.map(\.quantity) == [.insulinSensitivity])
        #expect(throws: ProposalError.self) {
            try TherapyProposal.make(carbRatio: 12, insulinSensitivity: 3, reason: reason, against: settings.therapy, at: start).get()
        }
    }

    @Test func outOfRangeValuesAndMissingReasonsAreRefused() {
        let therapy = settings.therapy
        #expect(throws: ProposalError.self) { try TherapyProposal.make(carbRatio: 200, insulinSensitivity: nil, reason: reason, against: therapy, at: start).get() }
        #expect(throws: ProposalError.self) { try TherapyProposal.make(carbRatio: nil, insulinSensitivity: 0, reason: reason, against: therapy, at: start).get() }
        #expect(throws: ProposalError.self) { try TherapyProposal.make(carbRatio: 13, insulinSensitivity: nil, reason: "  ", against: therapy, at: start).get() }
        #expect(throws: ProposalError.self) { try TherapyProposal.make(carbRatio: nil, insulinSensitivity: nil, reason: reason, against: therapy, at: start).get() }
    }

    @Test func approvingAppliesTheValuesKeepsAVersionAndMarksItApproved() throws {
        let pending = try proposed(settings)
        let proposal = try #require(pending.visibleTherapyProposal)
        let approved = pending.approvingTherapyProposal(proposal, at: start.addingTimeInterval(60))
        #expect(approved.therapy.carbRatio == 13)
        #expect(approved.therapy.insulinSensitivity == 3.5)
        #expect(approved.therapy.insulinDuration == settings.therapy.insulinDuration)
        #expect(approved.therapyProposal?.status == .approved)
        #expect(approved.therapyProposal?.decidedAt == start.addingTimeInterval(60))
        #expect(approved.visibleTherapyProposal == nil)
        #expect(approved.therapyLearning.versions.map(\.therapy) == [settings.therapy, approved.therapy])
        #expect(approved.therapyLearning.versions.last?.evidence == "Proposed by Claude: \(reason)")
        #expect(Set(approved.therapyLearning.changes.map(\.quantity)) == [.carbRatio, .insulinSensitivity])

        // Approving twice (a second tap, or another device) changes nothing more.
        #expect(approved.approvingTherapyProposal(proposal, at: start.addingTimeInterval(120)) == approved)
    }

    @Test func rejectingChangesNothingButTheProposal() throws {
        let pending = try proposed(settings)
        let proposal = try #require(pending.visibleTherapyProposal)
        let rejected = pending.rejectingTherapyProposal(proposal, at: start)
        #expect(rejected.therapy == settings.therapy)
        #expect(rejected.therapyLearning == settings.therapyLearning)
        #expect(rejected.therapyProposal?.status == .rejected)
        #expect(rejected.visibleTherapyProposal == nil)
        #expect(rejected.approvingTherapyProposal(proposal, at: start) == rejected)
    }

    @Test func aProposalMadeAgainstOtherValuesIsNotShownOrApplied() throws {
        let pending = try proposed(settings)
        let proposal = try #require(pending.visibleTherapyProposal)
        var edited = pending.editingTherapy(TherapySettings(insulinSensitivity: 2.8, carbRatio: 12), at: start)
        #expect(edited.visibleTherapyProposal == nil)
        edited = edited.approvingTherapyProposal(proposal, at: start)
        #expect(edited.therapy.insulinSensitivity == 2.8)
        #expect(edited.therapyProposal?.status == .pending)
    }

    @Test func theSnapshotMentionsAPendingProposal() throws {
        let pending = try proposed(settings)
        let text = claudeSnapshot(
            readings: [], doses: [], meals: [], latest: nil, sensorActivation: nil, forecast: nil, forecastReview: nil,
            settings: pending, suggestions: [], window: .day, now: start, timeZone: TimeZone(identifier: "Europe/Oslo")!
        )
        #expect(text.contains("Proposed by Claude, waiting for the user's approval"))
    }
}

#if canImport(CryptoKit)
@MainActor
@Suite struct TherapyProposalSyncTests {
    private let clock = TestClock(Date(timeIntervalSince1970: 1_790_000_000))
    private let server = FakeSyncServer()

    private func device(_ therapy: TherapySettings?) -> SimulatedDevice {
        let device = SimulatedDevice(server: server, clock: clock)
        if let therapy {
            var settings = Settings.default
            settings.therapy = therapy
            device.settings.save(settings)
        }
        return device
    }

    @Test func aProposalTheServerWritesReachesEveryDeviceAndTheDecisionComesBack() async throws {
        let therapy = TherapySettings(insulinSensitivity: 3, carbRatio: 12)
        let mac = device(therapy)
        try await mac.sync()
        let phone = device(nil)
        try await phone.sync()

        clock.advance(60)
        let proposal = try TherapyProposal.make(carbRatio: 13, insulinSensitivity: 3.5, reason: "Lows", against: therapy, at: clock.now).get()
        server.serverWrite(
            kind: TherapyProposalRecord.kind, id: SyncKind.settingsRecordId, at: clock.now,
            payload: try JSONValue(encoding: TherapyProposalRecord(proposal: proposal))
        )
        try await mac.sync()
        try await phone.sync()
        #expect(mac.settings.load().visibleTherapyProposal == proposal)
        #expect(phone.settings.load().visibleTherapyProposal == proposal)

        clock.advance(60)
        phone.settings.save(phone.settings.load().approvingTherapyProposal(proposal, at: clock.now))
        try await phone.sync()
        try await mac.sync()
        let onMac = mac.settings.load()
        #expect(onMac.therapy.carbRatio == 13)
        #expect(onMac.therapy.insulinSensitivity == 3.5)
        #expect(onMac.therapyProposal?.status == .approved)
        #expect(onMac.visibleTherapyProposal == nil)
        #expect(onMac.therapyLearning.versions.last?.evidence == "Proposed by Claude: Lows")
    }
}
#endif
