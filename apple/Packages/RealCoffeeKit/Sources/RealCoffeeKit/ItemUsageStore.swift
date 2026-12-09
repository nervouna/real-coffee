import Foundation

public struct ItemUsageStore {
    public static let defaultsKey = "realcoffee.itemUseCounts"

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
    }

    public var counts: [String: Int] {
        guard let stored = userDefaults.dictionary(forKey: Self.defaultsKey) else {
            return [:]
        }
        return stored.compactMapValues { value in
            (value as? Int).flatMap { $0 > 0 ? $0 : nil }
        }
    }

    public func count(for itemId: String) -> Int {
        counts[itemId] ?? 0
    }

    public func recordUse(itemId: String) {
        var next = counts
        next[itemId] = (next[itemId] ?? 0) &+ 1
        userDefaults.set(next, forKey: Self.defaultsKey)
    }

    public func clear() {
        userDefaults.removeObject(forKey: Self.defaultsKey)
    }
}
