import Foundation

/// A change to the carb ratio and/or insulin sensitivity proposed from outside the app (Claude, through the
/// Sync Server's MCP endpoint), with the reason for it. Nothing changes until the user approves it in the app.
public struct TherapyProposal: Equatable, Sendable, Codable, Identifiable {
    public enum Status: String, Equatable, Sendable, Codable {
        case pending, approved, rejected
    }

    public struct Change: Equatable, Sendable, Codable {
        public let quantity: TherapyQuantity
        /// The working value the proposal was made against; nil when it was unset.
        public let current: Double?
        public let proposed: Double

        public init(quantity: TherapyQuantity, current: Double?, proposed: Double) {
            self.quantity = quantity
            self.current = current
            self.proposed = proposed
        }
    }

    /// The only settings a Therapy Proposal can change.
    public static let quantities: [TherapyQuantity] = [.carbRatio, .insulinSensitivity]
    public static let maximumReasonLength = 500

    public let id: UUID
    public let date: Date
    public let changes: [Change]
    public let reason: String
    /// Who proposed it, shown with it and in the Change Log ("Claude").
    public let source: String
    public var status: Status
    public var decidedAt: Date?

    public init(
        id: UUID = UUID(),
        date: Date,
        changes: [Change],
        reason: String,
        source: String = "Claude",
        status: Status = .pending,
        decidedAt: Date? = nil
    ) {
        self.id = id
        self.date = date
        self.changes = changes
        self.reason = reason
        self.source = source
        self.status = status
        self.decidedAt = decidedAt
    }

    /// Builds a pending proposal against `therapy`, or says why it cannot be made.
    public static func make(
        carbRatio: Double?,
        insulinSensitivity: Double?,
        reason: String,
        against therapy: TherapySettings,
        at date: Date,
        source: String = "Claude"
    ) -> Result<TherapyProposal, ProposalError> {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { return .failure(ProposalError("A reason is required.")) }
        guard reason.count <= maximumReasonLength else {
            return .failure(ProposalError("The reason must be at most \(maximumReasonLength) characters."))
        }
        guard carbRatio != nil || insulinSensitivity != nil else {
            return .failure(ProposalError("Propose a carb ratio, an insulin sensitivity, or both."))
        }
        var proposed = therapy
        var changes: [Change] = []
        for (quantity, value) in [(TherapyQuantity.carbRatio, carbRatio), (.insulinSensitivity, insulinSensitivity)] {
            guard let value else { continue }
            guard value.isFinite else { return .failure(ProposalError("\(quantity.name) must be a number.")) }
            proposed[quantity] = value
            if therapy[quantity] != value { changes.append(Change(quantity: quantity, current: therapy[quantity], proposed: value)) }
        }
        if let message = proposed.validationError { return .failure(ProposalError(message)) }
        guard !changes.isEmpty else { return .failure(ProposalError("Those are already the working values; nothing to propose.")) }
        return .success(TherapyProposal(date: date, changes: changes, reason: reason, source: source))
    }

    public var isPending: Bool { status == .pending }

    /// "Carb ratio 12 g/u → 13 g/u, insulin sensitivity 4 mmol/L/u → 3.5 mmol/L/u"
    public var changeSummary: String {
        changes.map { change in
            let old = change.current.map { change.quantity.format($0) } ?? "unset"
            return "\(change.quantity.name) \(old) → \(change.quantity.format(change.proposed))"
        }
        .joined(separator: ", ")
    }

    /// What the Change Log and the Therapy Version say the change came from.
    public var evidence: String { "Proposed by \(source): \(reason)" }
}

public struct ProposalError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// The `therapyProposal` sync record: the latest Therapy Proposal, whatever its status. An empty
/// object when there has never been one.
public struct TherapyProposalRecord: Equatable, Sendable, Codable {
    public var proposal: TherapyProposal?

    public init(proposal: TherapyProposal?) {
        self.proposal = proposal
    }

    public static let kind = "therapyProposal"
}

public extension Settings {
    /// The Therapy Proposal to show: still pending, and made against the values in place now. One made
    /// against other values (they were changed since, here or on another device) is not shown.
    var visibleTherapyProposal: TherapyProposal? {
        guard let proposal = therapyProposal, proposal.isPending,
              proposal.changes.allSatisfy({ therapy[$0.quantity] == $0.current })
        else { return nil }
        return proposal
    }

    /// Applies the proposal, keeping a Therapy Version and Change Log entries, and marks it approved.
    func approvingTherapyProposal(_ proposal: TherapyProposal, at date: Date) -> Settings {
        guard visibleTherapyProposal?.id == proposal.id else { return self }
        var proposed = therapy
        for change in proposal.changes { proposed[change.quantity] = change.proposed }
        guard proposed.isValid else { return self }
        var updated = replacingTherapy(with: proposed, at: date, evidence: proposal.evidence)
        for change in proposal.changes { updated.therapyLearning.dismissed[change.quantity] = nil }
        updated.therapyProposal?.status = .approved
        updated.therapyProposal?.decidedAt = date
        return updated
    }

    func rejectingTherapyProposal(_ proposal: TherapyProposal, at date: Date) -> Settings {
        guard therapyProposal?.id == proposal.id, therapyProposal?.isPending == true else { return self }
        var updated = self
        updated.therapyProposal?.status = .rejected
        updated.therapyProposal?.decidedAt = date
        return updated
    }
}
