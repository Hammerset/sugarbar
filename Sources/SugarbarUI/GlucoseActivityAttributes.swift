#if os(iOS)
import ActivityKit
import SugarbarCore

/// The server names this type (`liveActivityAttributesType`) and its fields when it starts a Live Activity.
public struct GlucoseActivityAttributes: ActivityAttributes {
    public typealias ContentState = LockScreenState

    /// Epoch seconds; the newest of two wins when a renewal overlaps the one before.
    public var startedAt: Int

    public init(startedAt: Int) {
        self.startedAt = startedAt
    }
}
#endif
