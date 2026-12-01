import Foundation

/// A throwaway defaults suite. Removed with its Suite instance after the test, or by `remove()` in a `defer`.
final class TestDefaults {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "sugarbar.test.\(UUID().uuidString)")
    let defaults: UserDefaults

    /// A suite named by a path keeps its plist there: one in ~/Library/Preferences can't be removed
    /// reliably, because cfprefsd writes it back after the test.
    init() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: directory.appending(path: "defaults").path)!
    }

    deinit {
        remove()
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
