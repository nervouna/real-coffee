import Foundation
import Testing
@testable import RealCoffeeKit

struct ItemUsageStoreTests {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "io.damao.realcoffee.tests.usage.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test
    func recordsAndClearsCountsPerItem() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ItemUsageStore(userDefaults: defaults)

        #expect(store.count(for: "a") == 0)
        store.recordUse(itemId: "a")
        store.recordUse(itemId: "a")
        store.recordUse(itemId: "b")
        #expect(store.count(for: "a") == 2)
        #expect(store.count(for: "b") == 1)
        #expect(ItemUsageStore(userDefaults: defaults).count(for: "a") == 2)

        store.clear()
        #expect(store.count(for: "a") == 0)
        #expect(store.counts.isEmpty)
    }

    @Test
    func writesOnlyItemIdsAndIntegers() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ItemUsageStore(userDefaults: defaults)
        store.recordUse(itemId: "id-1")
        store.recordUse(itemId: "id-2")
        store.recordUse(itemId: "id-2")

        let written = defaults.persistentDomain(forName: suite) ?? [:]
        #expect(Set(written.keys) == [ItemUsageStore.defaultsKey])
        let stored = written[ItemUsageStore.defaultsKey] as? [String: Any]
        #expect(stored?.keys.sorted() == ["id-1", "id-2"])
        #expect(stored?.values.allSatisfy { $0 is Int } == true)
    }

    @Test
    func ignoresMalformedStoredValues() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["a": "three", "b": 2, "c": -4], forKey: ItemUsageStore.defaultsKey)
        #expect(ItemUsageStore(userDefaults: defaults).counts == ["b": 2])
    }
}
