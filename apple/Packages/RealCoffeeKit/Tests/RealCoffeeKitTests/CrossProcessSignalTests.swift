import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct CrossProcessSignalTests {
    private let userKeyQuery = KeychainLookupQuery(
        service: "io.damao.realcoffee.test",
        account: KeychainStore.userKeyAccount,
        accessGroup: nil
    )

    @MainActor
    private func makePair(
        fixture: SharedStoreFixture,
        notifier: InProcessCrossProcessNotifier
    ) async throws -> (app: VaultStore, appEngine: MockVaultEngine, extensionStore: VaultStore, extensionEngine: MockVaultEngine) {
        let appEngine = MockVaultEngine()
        let extensionEngine = MockVaultEngine()
        let app = fixture.makeStore(engine: appEngine, notifier: notifier)
        let extensionStore = fixture.makeStore(engine: extensionEngine, notifier: notifier)
        try await fixture.signIn(app)
        try await fixture.signIn(extensionStore)
        return (app, appEngine, extensionStore, extensionEngine)
    }

    private func userKeyWrites(_ fixture: SharedStoreFixture) -> [KeychainWriteRequest] {
        fixture.keychainBackend.writeHistory.filter { $0.account == KeychainStore.userKeyAccount }
    }

    @Test
    @MainActor
    func lockInOneStoreLocksEveryOtherStoreWithoutEchoing() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)
        #expect(pair.extensionStore.status == .unlocked)

        try await pair.app.lock()
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.app.settleCrossProcessSignals()

        #expect(pair.app.status == .locked)
        #expect(pair.extensionStore.status == .locked)
        #expect(pair.extensionStore.items.isEmpty)
        #expect(pair.extensionEngine.lockCallCount == 1)
        #expect(pair.appEngine.lockCallCount == 1)
        #expect(notifier.postedCount(.lock) == 1)
    }

    @Test
    @MainActor
    func repeatedLockSignalsAreIdempotent() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)

        notifier.post(.lock)
        notifier.post(.lock)
        notifier.post(.lock)
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.app.settleCrossProcessSignals()

        #expect(pair.app.status == .locked)
        #expect(pair.extensionStore.status == .locked)
        #expect(pair.extensionEngine.lockCallCount == 1)
        #expect(pair.appEngine.lockCallCount == 1)
        #expect(notifier.postedCount(.lock) == 3)
    }

    @Test
    @MainActor
    func signOutInOneStoreSignsOutEveryOtherStoreAndClearsMemory() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)
        #expect(pair.extensionStore.email == "alice@example.com")

        try await pair.app.signOut()
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.app.settleCrossProcessSignals()

        #expect(pair.app.status == .signedOut)
        #expect(pair.extensionStore.status == .signedOut)
        #expect(pair.extensionStore.email == nil)
        #expect(pair.extensionStore.baseUrl == nil)
        #expect(pair.extensionStore.items.isEmpty)
        #expect(pair.extensionStore.profile == nil)
        #expect(!pair.extensionStore.hasBiometricKeyStored)
        #expect(pair.extensionEngine.lockCallCount == 1)
        #expect(pair.extensionEngine.signOutCallCount == 0)
        #expect(try pair.extensionStore.keychainStore.loadAccountMetadata() == nil)
    }

    @Test
    @MainActor
    func lockSignalSignsOutStoreWhosePersistedAccountChanged() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)

        try pair.extensionStore.keychainStore.saveAccountMetadata(
            KeychainAccountMetadata(
                baseUrl: "https://vault.example",
                email: "bob@example.com",
                deviceId: "device-2"
            )
        )
        notifier.post(.lock)
        await pair.extensionStore.settleCrossProcessSignals()

        #expect(pair.extensionStore.status == .signedOut)
        #expect(pair.extensionStore.email == nil)
    }

    @Test
    @MainActor
    func lockSignalIsIgnoredByStoresWithoutAnAccountAndByNotifierlessStores() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let idle = fixture.makeStore(notifier: notifier)
        let isolated = fixture.makeStore()
        try await fixture.signIn(isolated)

        notifier.post(.lock)
        await idle.settleCrossProcessSignals()

        #expect(idle.status == .signedOut)
        #expect(isolated.status == .unlocked)
    }

    @Test
    @MainActor
    func idleAutoLockBroadcastsToOtherStores() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)

        pair.app.idleAutoLockTimeoutSeconds = 0.05
        for _ in 0..<400 where pair.app.status == .unlocked {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await pair.extensionStore.settleCrossProcessSignals()

        #expect(pair.app.status == .locked)
        #expect(pair.extensionStore.status == .locked)
    }

    @Test
    @MainActor
    func policyChangeReachesOtherStoreAndKeyFollowsStricterSetting() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)
        #expect(pair.extensionStore.allowDevicePasscodeFallback)

        pair.app.allowDevicePasscodeFallback = false
        await pair.app.settleBiometricKeyOperations()
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.extensionStore.settleBiometricKeyOperations()

        #expect(!pair.extensionStore.allowDevicePasscodeFallback)
        #expect(pair.extensionStore.isBiometricUnlockEnabled)
        #expect(pair.extensionStore.hasBiometricKeyStored)
        #expect(userKeyWrites(fixture).last?.accessControl == .biometryCurrentSet)
        #expect(notifier.postedCount(.policyChanged) == 1)

        let writesAfterReconcile = userKeyWrites(fixture).count
        try await pair.extensionStore.lock()
        try await pair.extensionStore.unlockWithPassword("MasterPassword!2026")
        await pair.extensionStore.settleBiometricKeyOperations()
        #expect(userKeyWrites(fixture).count == writesAfterReconcile + 1)
        #expect(userKeyWrites(fixture).last?.accessControl == .biometryCurrentSet)
    }

    @Test
    @MainActor
    func reconcilingAnAlreadyReconciledKeyDoesNotRewriteIt() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)

        pair.app.allowDevicePasscodeFallback = false
        await pair.app.settleBiometricKeyOperations()
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.extensionStore.settleBiometricKeyOperations()
        await pair.app.settleCrossProcessSignals()
        await pair.app.settleBiometricKeyOperations()
        let writes = userKeyWrites(fixture).count
        let deletes = fixture.keychainBackend.deleteHistory.count

        notifier.post(.policyChanged)
        notifier.post(.policyChanged)
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.app.settleCrossProcessSignals()
        await pair.extensionStore.settleBiometricKeyOperations()
        await pair.app.settleBiometricKeyOperations()

        #expect(userKeyWrites(fixture).count == writes)
        #expect(fixture.keychainBackend.deleteHistory.count == deletes)
        #expect(try fixture.keychainBackend.exists(userKeyQuery))
    }

    @Test
    @MainActor
    func disablingBiometricsInOneStoreDeletesKeyEverywhere() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)

        pair.app.isBiometricUnlockEnabled = false
        await pair.app.settleBiometricKeyOperations()
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.extensionStore.settleBiometricKeyOperations()

        #expect(!pair.extensionStore.isBiometricUnlockEnabled)
        #expect(!pair.extensionStore.hasBiometricKeyStored)
        #expect(!(try fixture.keychainBackend.exists(userKeyQuery)))
    }

    @Test
    @MainActor
    func lockedStoreKeepsKeyThatAnUnlockedPeerAlreadyResavedUnderNewPolicy() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)
        try await pair.extensionStore.lock()
        await pair.app.settleCrossProcessSignals()
        #expect(pair.app.status == .locked)
        try await pair.app.unlockWithPassword("MasterPassword!2026")
        await pair.app.settleBiometricKeyOperations()
        #expect(pair.app.status == .unlocked)

        pair.app.allowDevicePasscodeFallback = false
        await pair.app.settleBiometricKeyOperations()
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.extensionStore.settleBiometricKeyOperations()

        #expect(!pair.extensionStore.allowDevicePasscodeFallback)
        #expect(pair.extensionStore.status == .locked)
        #expect(try fixture.keychainBackend.exists(userKeyQuery))
        #expect(userKeyWrites(fixture).last?.accessControl == .biometryCurrentSet)

        try await pair.extensionStore.unlockWithBiometrics()
        #expect(pair.extensionStore.status == .unlocked)
    }

    @Test
    @MainActor
    func lockedStoresDropKeyBoundToOldPolicyWhenNobodyCanResaveIt() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)
        try await pair.app.lock()
        await pair.extensionStore.settleCrossProcessSignals()
        #expect(pair.extensionStore.status == .locked)

        pair.app.allowDevicePasscodeFallback = false
        await pair.app.settleBiometricKeyOperations()
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.extensionStore.settleBiometricKeyOperations()

        #expect(!(try fixture.keychainBackend.exists(userKeyQuery)))
        #expect(!pair.extensionStore.hasBiometricKeyStored)
        #expect(!pair.extensionStore.allowDevicePasscodeFallback)
    }

    @Test
    @MainActor
    func unlockedStoreWithoutRecordedPolicyResavesKeyOnPolicySignal() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await makePair(fixture: fixture, notifier: notifier)
        fixture.defaults.removeObject(forKey: "realcoffee.biometricKeyPolicySignature")
        fixture.defaults.set(false, forKey: "realcoffee.allowDevicePasscodeFallback")
        let writes = userKeyWrites(fixture).count

        notifier.post(.policyChanged)
        await pair.extensionStore.settleCrossProcessSignals()
        await pair.app.settleCrossProcessSignals()
        await pair.extensionStore.settleBiometricKeyOperations()
        await pair.app.settleBiometricKeyOperations()

        #expect(!pair.extensionStore.allowDevicePasscodeFallback)
        #expect(!pair.app.allowDevicePasscodeFallback)
        #expect(userKeyWrites(fixture).count > writes)
        #expect(userKeyWrites(fixture).last?.accessControl == .biometryCurrentSet)
    }

    @Test
    func darwinNotifierDeliversPostedSignalsToObserversOfTheSameName() async throws {
        let namespace = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let notifier = DarwinCrossProcessNotifier(namespace: namespace)
        let received = ReceivedCounter()
        let observation = await MainActor.run {
            notifier.observe(.lock) { received.increment(origin: $0) }
        }
        let unrelated = await MainActor.run {
            notifier.observe(.policyChanged) { _ in received.incrementUnrelated() }
        }

        notifier.post(.lock, origin: 0xABCDEF)
        for _ in 0..<400 where received.count == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(received.count == 1)
        #expect(received.lastOrigin == 0xABCDEF)
        #expect(received.unrelatedCount == 0)

        observation.cancel()
        notifier.post(.lock, origin: 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(received.count == 1)
        unrelated.cancel()
    }

    @Test
    func signalNamesMatchTheDocumentedDarwinNotificationNames() {
        #expect(CrossProcessSignal.lock.notificationName() == "io.damao.realcoffee.lock")
        #expect(CrossProcessSignal.policyChanged.notificationName() == "io.damao.realcoffee.policyChanged")
    }
}

private final class ReceivedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var received = 0
    private var unrelated = 0

    var count: Int { lock.withLock { received } }
    var unrelatedCount: Int { lock.withLock { unrelated } }

    private var origin: UInt64?

    var lastOrigin: UInt64? { lock.withLock { origin } }

    func increment(origin delivered: UInt64?) {
        lock.withLock {
            received += 1
            origin = delivered
        }
    }

    func incrementUnrelated() {
        lock.withLock { unrelated += 1 }
    }
}
