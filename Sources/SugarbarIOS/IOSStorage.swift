import SugarbarCore

/// One History store and one gated pair of Settings and Meals stores for the whole app, so foreground
/// and background refreshes write through the same stores and gate.
enum IOSStorage {
    static let history: HistoryStore = FileHistoryStore()
    static let gated = GatedStorage(historyHasData: history.earliestReadingDate() != nil)
}
