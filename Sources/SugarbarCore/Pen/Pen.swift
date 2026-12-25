import Foundation

/// A pen sugarbar scans itself. The pen does not know its insulin, so the user names it once.
public struct Pen: Codable, Equatable, Sendable, Identifiable {
    public let serial: String
    public var name: String
    public var kind: InsulinKind
    public var insulinName: String?
    public var settingsChangedAt: Date
    /// Goes up when the pen's clock starts over, so entries before and after never share an identity.
    public var epoch: Int
    /// Pen time of the first entry that was wanted; older ones were left behind on the first scan.
    public var importFrom: Int
    /// Pen time up to which the log has been read without a gap.
    public var completeThrough: Int?
    public var lastClock: Int
    public var lastReadAt: Date
    /// The last scan broke off, so Doses may be missing after `completeThrough`.
    public var lastReadWasIncomplete: Bool
    /// When a scan last got everything.
    public var lastCompleteReadAt: Date?

    public var id: String { serial }

    /// Entries from before this pen time are known. A day is read again, so an entry missed for any reason still turns up.
    var neededSince: Int {
        completeThrough.map { max(importFrom, $0 - 86400) } ?? importFrom
    }

    /// The other device's copy, keeping the newer settings and the furthest progress of the two.
    func merged(with other: Pen) -> Pen {
        var merged = other
        if settingsChangedAt > other.settingsChangedAt {
            merged.name = name
            merged.kind = kind
            merged.insulinName = insulinName
            merged.settingsChangedAt = settingsChangedAt
        }
        if (epoch, completeThrough ?? -1, lastReadAt) > (other.epoch, other.completeThrough ?? -1, other.lastReadAt) {
            merged.epoch = epoch
            merged.importFrom = importFrom
            merged.completeThrough = completeThrough
            merged.lastClock = lastClock
            merged.lastReadAt = lastReadAt
            merged.lastReadWasIncomplete = lastReadWasIncomplete
            merged.lastCompleteReadAt = lastCompleteReadAt
        }
        return merged
    }
}

/// What ties a Dose to its place in a pen's log.
public struct PenDoseInfo: Codable, Equatable, Sendable {
    public enum Mark: String, Codable, Sendable {
        /// Looks like a priming shot.
        case priming
        /// May be a priming shot, a new cartridge being flushed, or a Dose: only the user knows, so they are asked.
        case unsure
        /// The same, and Glooko has the pen's Doses around it, but not this one.
        case unsureNotInGlooko
        /// Looks like a priming shot, but was also entered by hand.
        case primingButEntered
        /// Glooko has the pen's Doses around it, but not this one.
        case notInGlooko
        case user
    }

    public let serial: String
    public let epoch: Int
    public let penTime: Int
    /// Tells apart entries with the same second and units.
    public let twin: Int
    /// Not counted anywhere. The entry is kept, so the next scan does not bring it back.
    public var isLeftOut: Bool
    public var mark: Mark?
    /// Set once the user has chosen; scans never change it after that.
    public var decidedAt: Date?

    public init(serial: String, epoch: Int = 0, penTime: Int, twin: Int = 0, isLeftOut: Bool = false, mark: Mark? = nil, decidedAt: Date? = nil) {
        self.serial = serial
        self.epoch = epoch
        self.penTime = penTime
        self.twin = twin
        self.isLeftOut = isLeftOut
        self.mark = mark
        self.decidedAt = decidedAt
    }

    /// A mark this version does not know must not cost the Dose.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serial = try container.decode(String.self, forKey: .serial)
        epoch = try container.decode(Int.self, forKey: .epoch)
        penTime = try container.decode(Int.self, forKey: .penTime)
        twin = try container.decode(Int.self, forKey: .twin)
        isLeftOut = try container.decode(Bool.self, forKey: .isLeftOut)
        mark = try container.decodeIfPresent(String.self, forKey: .mark).flatMap(Mark.init)
        decidedAt = try container.decodeIfPresent(Date.self, forKey: .decidedAt)
    }

    public var isDecidedByUser: Bool { decidedAt != nil }
    /// Counted, but worth a look.
    public var needsCheck: Bool { !isLeftOut && !isDecidedByUser && mark != nil }
    /// The user has yet to say whether this was priming or a Dose. It counts until then, but does not go to Glooko.
    public var awaitsAnswer: Bool { needsCheck && (mark == .unsure || mark == .unsureNotInGlooko) }
}

/// Which of two copies of one pen Dose to keep when another device sends its own: the user's own choice beats a scan's.
func mergedPenDose(local: InsulinDose, remote: InsulinDose) -> InsulinDose {
    switch (local.pen?.decidedAt, remote.pen?.decidedAt) {
    case (.some, nil): local
    case let (mine?, theirs?): mine > theirs ? local : remote
    default: remote
    }
}
