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
        fixture.defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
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
        fixture.defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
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

    @Test(.timeLimit(.minutes(1)))
    func darwinNotifierDeliversPostedSignalsToObserversOfTheSameName() async throws {
        let namespace = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let notifier = DarwinCrossProcessNotifier(namespace: namespace)
        let received = ReceivedCounter()
        let delivery = AsyncStream.makeStream(of: UInt64?.self)
        let observation = await MainActor.run {
            notifier.observe(.lock) { origin in
                received.increment(origin: origin)
                delivery.continuation.yield(origin)
            }
        }
        let unrelated = await MainActor.run {
            notifier.observe(.policyChanged) { _ in received.incrementUnrelated() }
        }

        notifier.post(.lock, origin: 0xABCDEF)
        var deliveryIterator = delivery.stream.makeAsyncIterator()
        _ = await deliveryIterator.next()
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

    @Test
    func onlyTheForbiddenStoragePolicySignalsInTheProductionNamespace() {
        #expect(CrossProcessSignal.namespace(for: .forbidden) == "io.damao.realcoffee")
        let unsigned = CrossProcessSignal.namespace(for: .allowed)
        let productionNames = Set(CrossProcessSignal.allCases.map { $0.notificationName() })
        let unsignedNames = Set(CrossProcessSignal.allCases.map { $0.notificationName(namespace: unsigned) })
        #expect(unsigned != CrossProcessSignal.defaultNamespace)
        #expect(productionNames.isDisjoint(with: unsignedNames))
    }

    #if os(macOS)
    @Test
    @MainActor
    func liveStoresUnderTheUnsignedPolicyAskForTheUnsignedNamespace() throws {
        var requested: [String] = []
        _ = try VaultStore.live(storageFallback: .allowed) { namespace in
            requested.append(namespace)
            return InProcessCrossProcessNotifier()
        }
        let live = VaultStore.liveOrUnavailable(storageFallback: .allowed) { namespace in
            requested.append(namespace)
            return InProcessCrossProcessNotifier()
        }

        #expect(live.configurationFailure == nil)
        #expect(requested == Array(repeating: CrossProcessSignal.namespace(for: .allowed), count: 2))
        #expect(!requested.contains(CrossProcessSignal.defaultNamespace))
    }
    #endif

    @Test
    @MainActor
    func unsignedLocksNeverReachTheInstalledAppNamespace() async throws {
        let processes = try await SignalingProcesses.make()
        defer { processes.tearDown() }

        try await processes.unsignedApp.store.lock()
        try await waitUntil { processes.unsignedLocks.count >= 1 }
        try await processes.unsignedHost.store.lock()
        try await waitUntil { processes.unsignedLocks.count >= 2 }
        try await Task.sleep(nanoseconds: 200_000_000)
        await processes.installed.store.settleCrossProcessSignals()

        #expect(processes.unsignedLocks.count >= 2)
        #expect(processes.productionLocks.count == 0)
        #expect(processes.installed.store.status == .unlocked)
        #expect(processes.installed.engine.lockCallCount == 0)
    }

    @Test
    @MainActor
    func installedAppLockNeverReachesUnsignedProcesses() async throws {
        let processes = try await SignalingProcesses.make()
        defer { processes.tearDown() }

        try await processes.installed.store.lock()
        try await waitUntil { processes.productionLocks.count >= 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        await processes.unsignedApp.store.settleCrossProcessSignals()
        await processes.unsignedHost.store.settleCrossProcessSignals()

        #expect(processes.productionLocks.count == 1)
        #expect(processes.unsignedLocks.count == 0)
        #expect(processes.unsignedApp.store.status == .unlocked)
        #expect(processes.unsignedHost.store.status == .unlocked)
        #expect(processes.unsignedApp.engine.lockCallCount == 0)
        #expect(processes.unsignedHost.engine.lockCallCount == 0)
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

@MainActor
private struct SignalingProcesses {
    struct Member {
        let fixture: SharedStoreFixture
        let store: VaultStore
        let engine: MockVaultEngine
    }

    let installed: Member
    let unsignedApp: Member
    let unsignedHost: Member
    let productionLocks: ReceivedCounter
    let unsignedLocks: ReceivedCounter
    let observations: [any CrossProcessObservation]

    static func make() async throws -> SignalingProcesses {
        let base = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let production = CrossProcessSignal.namespace(for: .forbidden, base: base)
        let unsigned = CrossProcessSignal.namespace(for: .allowed, base: base)
        #expect(production == base)
        #expect(unsigned != production)

        let productionLocks = ReceivedCounter()
        let unsignedLocks = ReceivedCounter()
        let observations = [
            DarwinCrossProcessNotifier(namespace: production).observe(.lock) { productionLocks.increment(origin: $0) },
            DarwinCrossProcessNotifier(namespace: unsigned).observe(.lock) { unsignedLocks.increment(origin: $0) },
        ]
        return SignalingProcesses(
            installed: try await signedIn(namespace: production),
            unsignedApp: try await signedIn(namespace: unsigned),
            unsignedHost: try await signedIn(namespace: unsigned),
            productionLocks: productionLocks,
            unsignedLocks: unsignedLocks,
            observations: observations
        )
    }

    private static func signedIn(namespace: String) async throws -> Member {
        let fixture = SharedStoreFixture()
        let engine = MockVaultEngine()
        let store = fixture.makeStore(engine: engine, notifier: DarwinCrossProcessNotifier(namespace: namespace))
        try await fixture.signIn(store)
        return Member(fixture: fixture, store: store, engine: engine)
    }

    func tearDown() {
        for observation in observations {
            observation.cancel()
        }
        for member in [installed, unsignedApp, unsignedHost] {
            member.fixture.tearDown()
        }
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
