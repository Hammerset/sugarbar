import SugarbarCore

/// One History store and one gated pair of Settings and Meals stores for the whole app, so the view
/// model, the settings sheets and background refreshes all write through the same gate.
enum IOSStorage {
    static let history: HistoryStore = FileHistoryStore()
    static let gated = GatedStorage(historyHasData: history.earliestReadingDate() != nil)
}
