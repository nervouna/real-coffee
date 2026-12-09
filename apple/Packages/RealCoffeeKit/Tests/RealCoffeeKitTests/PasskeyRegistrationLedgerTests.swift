import Foundation
import Testing
@testable import RealCoffeeKit

private final class InterleavingDefaults: UserDefaults, @unchecked Sendable {
    var beforeNextWrite: (() -> Void)?

    private func runPendingInterleave() {
        let pending = beforeNextWrite
        beforeNextWrite = nil
        pending?()
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        runPendingInterleave()
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        runPendingInterleave()
        super.removeObject(forKey: defaultName)
    }
}

@Suite
struct PasskeyRegistrationLedgerTests {
    private func makeDefaults() throws -> (InterleavingDefaults, String) {
        let suiteName = "io.damao.realcoffee.tests.ledger.\(UUID().uuidString)"
        let defaults = try #require(InterleavingDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    private func record(_ fingerprint: String) -> PasskeyRegistrationRecord {
        PasskeyRegistrationRecord(
            fingerprint: fingerprint,
            attachesToExistingItem: false,
            startedAtUnixSecs: 1_000,
            abandoned: false,
            credentialKey: nil
        )
    }

    private func ledgerEntries(_ defaults: UserDefaults, suiteName: String) -> [String: Data] {
        (defaults.persistentDomain(forName: suiteName) ?? [:]).compactMapValues { $0 as? Data }
    }

    @Test
    func interleavedRemovalsFromTwoHoldersLeaveNoRecord() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let app = PasskeyRegistrationLedger(defaults: defaults)
        let autoFill = PasskeyRegistrationLedger(defaults: defaults)
        app.insert(record("A"))
        autoFill.insert(record("B"))

        defaults.beforeNextWrite = { autoFill.remove(fingerprint: "B") }
        app.remove(fingerprint: "A")

        #expect(app.records.isEmpty)
        #expect(autoFill.records.isEmpty)
    }

    @Test
    func interleavedAbandonDoesNotResurrectAnotherTicketsRemovedRecord() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let app = PasskeyRegistrationLedger(defaults: defaults)
        let autoFill = PasskeyRegistrationLedger(defaults: defaults)
        app.insert(record("A"))
        autoFill.insert(record("B"))

        defaults.beforeNextWrite = { autoFill.remove(fingerprint: "B") }
        app.markAbandoned(fingerprint: "A", credentialIdRaw: Data([1, 2, 3]))

        #expect(app.records.map(\.fingerprint) == ["A"])
        #expect(app.records.first?.abandoned == true)
    }

    @Test
    func markAbandonedLeavesAnotherTicketsStoredRecordByteIdentical() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ledger = PasskeyRegistrationLedger(defaults: defaults)
        ledger.insert(record("A"))
        ledger.insert(record("B"))
        let before = ledgerEntries(defaults, suiteName: suiteName)

        ledger.markAbandoned(fingerprint: "A", credentialIdRaw: Data([1, 2, 3]))

        let after = ledgerEntries(defaults, suiteName: suiteName)
        let changedKeys = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        #expect(changedKeys.count == 1)
        #expect(changedKeys.allSatisfy { $0.hasSuffix(".A") })
        #expect(ledger.records.first { $0.fingerprint == "B" } == record("B"))
    }

    @Test
    func readingDropsTheLegacyArrayKeyAndRemoveAllClearsEveryRecord() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ledger = PasskeyRegistrationLedger(defaults: defaults)
        defaults.set(try JSONEncoder().encode([record("L")]), forKey: PasskeyRegistrationLedger.legacyDefaultsKey)
        ledger.insert(record("A"))
        ledger.insert(record("B"))

        #expect(ledger.records.map(\.fingerprint) == ["A", "B"])
        #expect(defaults.object(forKey: PasskeyRegistrationLedger.legacyDefaultsKey) == nil)

        ledger.removeAll()

        #expect(ledger.records.isEmpty)
        #expect(ledgerEntries(defaults, suiteName: suiteName).isEmpty)
    }
}
