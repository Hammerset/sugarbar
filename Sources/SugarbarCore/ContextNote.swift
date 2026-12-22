import Foundation

public enum ContextKind: String, Codable, Sendable, CaseIterable {
    case illness, exercise, stress, alcohol, medication, sensor, site, therapy, fact, other

    public var label: String {
        switch self {
        case .illness: "Illness"
        case .exercise: "Exercise"
        case .stress: "Stress"
        case .alcohol: "Alcohol"
        case .medication: "Medication"
        case .sensor: "Sensor trouble"
        case .site: "Injection site"
        case .therapy: "About my therapy"
        case .fact: "Good to know"
        case .other: "Other"
        }
    }

    /// Things that happen, as opposed to what is true in general.
    public var isEvent: Bool { self != .therapy && self != .fact }

    /// How long after it ends an event may still show in glucose.
    var aftermath: TimeInterval {
        switch self {
        case .illness, .medication: 24 * 3600
        case .exercise, .alcohol: 12 * 3600
        case .site: 6 * 3600
        case .stress, .other: 3 * 3600
        case .sensor: 2 * 3600
        case .therapy, .fact: 0
        }
    }
}

/// Something about the user worth remembering: an event with a time, a remark on a Meal, or a standing fact.
public struct ContextNote: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var kind: ContextKind
    public var text: String
    /// Nil for a standing fact.
    public var start: Date?
    /// Nil for a moment, or while `isOngoing`.
    public var end: Date?
    public var isOngoing: Bool
    /// The Meal or Food the note is about.
    public var mealId: UUID?
    public var foodId: UUID?
    /// Meals in its time (or the Meal it is about) are left out of what is learned about Foods.
    public var leavesOutMeals: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: ContextKind,
        text: String,
        start: Date? = nil,
        end: Date? = nil,
        isOngoing: Bool = false,
        mealId: UUID? = nil,
        foodId: UUID? = nil,
        leavesOutMeals: Bool? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.start = start
        self.end = end
        self.isOngoing = isOngoing
        self.mealId = mealId
        self.foodId = foodId
        self.leavesOutMeals = leavesOutMeals ?? (kind.isEvent && kind != .other)
        self.createdAt = createdAt
    }

    /// A kind a newer version added reads as `other`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            kind: (try? container.decode(ContextKind.self, forKey: .kind)) ?? .other,
            text: try container.decodeIfPresent(String.self, forKey: .text) ?? "",
            start: try container.decodeIfPresent(Date.self, forKey: .start),
            end: try container.decodeIfPresent(Date.self, forKey: .end),
            isOngoing: try container.decodeIfPresent(Bool.self, forKey: .isOngoing) ?? false,
            mealId: try container.decodeIfPresent(UUID.self, forKey: .mealId),
            foodId: try container.decodeIfPresent(UUID.self, forKey: .foodId),
            leavesOutMeals: try container.decodeIfPresent(Bool.self, forKey: .leavesOutMeals),
            createdAt: try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        )
    }

    public static let maximumTextLength = 1000

    public var validationError: String? {
        if text.count > Self.maximumTextLength { return "A note can be at most \(Self.maximumTextLength) characters." }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, start == nil { return "Write something to remember." }
        if start == nil, end != nil || isOngoing { return "A note with an end needs a start." }
        if let start, let end, end < start { return "The end is before the start." }
        return nil
    }

    public var isValid: Bool { validationError == nil }

    /// When it was going on; nil for a standing fact.
    public func interval(now: Date) -> ClosedRange<Date>? {
        guard let start else { return nil }
        return start...max(start, end ?? (isOngoing ? now : start))
    }

    /// It was going on, or may still have been felt, at some point in `span`.
    func mayAffect(_ span: ClosedRange<Date>, now: Date) -> Bool {
        guard leavesOutMeals, mealId == nil, let interval = interval(now: now) else { return false }
        return interval.lowerBound <= span.upperBound && interval.upperBound.addingTimeInterval(kind.aftermath) >= span.lowerBound
    }
}

/// Standing facts first, then the notes going on at some point in `span`, newest first.
public func contextNotes(_ notes: [ContextNote], in span: ClosedRange<Date>, now: Date) -> [ContextNote] {
    let standing = notes.filter { $0.start == nil }.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    let events = notes.filter { $0.interval(now: now)?.overlaps(span) == true }.sorted { ($0.start!, $0.id.uuidString) > ($1.start!, $1.id.uuidString) }
    return standing + events
}
