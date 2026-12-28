import Foundation
import Testing
@testable import RealCoffeeKit

final class ManualClock: @unchecked Sendable {
    private struct Sleeper {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private let origin: Date
    private var elapsed: Duration = .zero
    private var sleepers: [UUID: Sleeper] = [:]

    init(origin: Date) {
        self.origin = origin
    }

    var vaultStoreClock: VaultStoreClock {
        VaultStoreClock(now: { [self] in now }, sleep: { [self] in try await sleep(for: $0) })
    }

    var now: Date {
        lock.withLock { origin.addingTimeInterval(Self.seconds(elapsed)) }
    }

    var pendingSleepers: Int {
        lock.withLock { sleepers.count }
    }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let cancelled = lock.withLock { () -> Bool in
                    if Task.isCancelled {
                        return true
                    }
                    sleepers[id] = Sleeper(deadline: elapsed + duration, continuation: continuation)
                    return false
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper = lock.withLock { sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [Sleeper] in
            elapsed += duration
            let dueIds = sleepers.filter { $0.value.deadline <= elapsed }.map(\.key)
            return dueIds.compactMap { sleepers.removeValue(forKey: $0) }
        }
        for sleeper in due {
            sleeper.continuation.resume()
        }
    }

    func waitForPendingSleepers(_ count: Int) async throws {
        _ = try await eventually { pendingSleepers == count ? true : nil }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
}

@MainActor
private struct AutomaticSyncFixture {
    static let lastSyncOrigin = Date(timeIntervalSince1970: 1_765_000_000)

    let tempDir: URL
    let engine = MockVaultEngine()
    let keychainBackend = MockKeychainBackend()
    let clock = ManualClock(origin: lastSyncOrigin)
    let store: VaultStore
    private let userDefaults: UserDefaults?

    init(idleAutoLockTimeoutSeconds: TimeInterval = 0, userDefaults: UserDefaults? = nil) {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-autosync-\(UUID().uuidString)", isDirectory: true)
        self.userDefaults = userDefaults
        let engine = engine
        store = Self.makeStore(
            tempDir: tempDir,
            keychainBackend: keychainBackend,
            clock: clock,
            userDefaults: userDefaults,
            engineFactory: { _, _, _, _ in engine }
        )
        store.idleAutoLockTimeoutSeconds = idleAutoLockTimeoutSeconds
    }

    func makeStore(opening engines: [MockVaultEngine], factoryGate: OneShotGate) -> VaultStore {
        let openings = EngineOpenings(engines)
        let store = Self.makeStore(
            tempDir: tempDir,
            keychainBackend: keychainBackend,
            clock: clock,
            userDefaults: userDefaults,
            engineFactory: { _, _, _, _ in
                let opened = openings.next()
                factoryGate.pass()
                return opened
            }
        )
        store.idleAutoLockTimeoutSeconds = 0
        return store
    }

    private static func makeStore(
        tempDir: URL,
        keychainBackend: MockKeychainBackend,
        clock: ManualClock,
        userDefaults: UserDefaults?,
        engineFactory: @escaping VaultStore.EngineFactory
    ) -> VaultStore {
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let keychain = KeychainStore(
            service: environment.keychainService,
            accessGroup: environment.keychainAccessGroup,
            backend: keychainBackend
        )
        let biometrics = MockBiometricAuthenticator()
        biometrics.attach(to: keychainBackend)
        return VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            userDefaults: userDefaults,
            engineFactory: engineFactory,
            clock: clock.vaultStoreClock
        )
    }

    func lockedOpening() -> MockVaultEngine {
        let opened = MockVaultEngine()
        opened.currentStatus = .locked
        opened.storedProfile = engine.storedProfile
        opened.storedSessionTokens = engine.storedSessionTokens
        opened.storedItems = [makeLogin("old")]
        opened.serverItems = [MockVaultEngine.sshItem("new")]
        opened.storedSshPrivateKeys = ["new": "ssh-key-new"]
        return opened
    }

    func signInAndLock() async throws {
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()
        await store.settleBiometricKeyOperations()
        await store.settleAutomaticSync()
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: tempDir)
    }
}

@Suite(.serialized)
struct AutomaticSyncTests {
    @Test
    @MainActor
    func passwordUnlockStartsOneRefreshAndReturnsWhileItIsPending() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        fixture.engine.serverItems = [makeLogin("new")]
        let gate = OneShotGate()
        fixture.engine.syncIfChangedGate = gate

        try await fixture.store.unlockWithPassword("MasterPassword!2026")

        #expect(fixture.store.status == .unlocked)
        try await gate.waitUntilEntered()
        #expect(fixture.engine.syncIfChangedCallCount == 0)
        gate.open()
        await fixture.store.settleAutomaticSync()
        #expect(gate.enteredCount == 1)
        #expect(fixture.engine.syncIfChangedCallCount == 1)
        #expect(fixture.engine.syncCallCount == 0)
        #expect(fixture.store.items.map(\.id) == ["new"])
        #expect(fixture.store.lastSyncAt == AutomaticSyncFixture.lastSyncOrigin)
    }

    @Test
    @MainActor
    func biometricUnlockStartsOneRefreshAndReturnsWhileItIsPending() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        let gate = OneShotGate()
        fixture.engine.syncIfChangedGate = gate

        try await fixture.store.unlockWithBiometrics()

        #expect(fixture.store.status == .unlocked)
        try await gate.waitUntilEntered()
        #expect(fixture.engine.syncIfChangedCallCount == 0)
        gate.open()
        await fixture.store.settleAutomaticSync()
        #expect(gate.enteredCount == 1)
        #expect(fixture.engine.syncIfChangedCallCount == 1)
        #expect(fixture.engine.syncCallCount == 0)
    }

    @Test
    @MainActor
    func failingAutomaticRefreshLeavesTheVaultUnlocked() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        fixture.engine.syncIfChangedFailure = FfiError.Auth(message: "offline")
        let attempts = OneShotGate()
        attempts.open()
        fixture.engine.syncIfChangedGate = attempts

        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        await fixture.store.settleAutomaticSync()
        try await fixture.store.lock()
        try await fixture.store.unlockWithBiometrics()
        await fixture.store.settleAutomaticSync()

        #expect(fixture.store.status == .unlocked)
        #expect(fixture.store.items.count == fixture.engine.storedItems.count)
        #expect(fixture.store.lastSyncAt == nil)
        #expect(attempts.enteredCount == 2)
        #expect(fixture.engine.syncIfChangedCallCount == 0)
        #expect(!fixture.store.syncInProgress)
    }

    @Test
    @MainActor
    func storeThatHasNotOptedInNeverSyncsOnItsOwn() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        #expect(!fixture.store.automaticSyncEnabled)

        fixture.store.appDidBecomeActive()
        await fixture.store.settleAutomaticSync()
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        try await fixture.store.lock()
        try await fixture.store.unlockWithBiometrics()
        fixture.store.appDidBecomeActive()
        await fixture.store.settleAutomaticSync()
        #expect(fixture.clock.pendingSleepers == 0)
        fixture.clock.advance(by: VaultStore.automaticSyncInterval)
        await fixture.store.settleAutomaticSync()

        #expect(fixture.store.status == .unlocked)
        #expect(fixture.engine.syncCallCount == 0)
        #expect(fixture.engine.syncIfChangedCallCount == 0)
        #expect(fixture.store.lastSyncAt == nil)
    }

    @Test
    @MainActor
    func activationWhileLockedRefreshesAndLeavesTheVaultLocked() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        fixture.engine.serverItems = [makeLogin("new")]

        fixture.store.appDidBecomeActive()
        await fixture.store.settleAutomaticSync()

        #expect(fixture.engine.syncIfChangedCallCount == 1)
        #expect(fixture.engine.syncCallCount == 0)
        #expect(fixture.store.status == .locked)
        #expect(fixture.store.items.isEmpty)
        #expect(fixture.store.lastSyncAt == AutomaticSyncFixture.lastSyncOrigin)
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        await fixture.store.settleAutomaticSync()
        #expect(fixture.store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func activationRefreshesRightAfterAnotherRefresh() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 1)

        fixture.store.appDidBecomeActive()
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 2)

        fixture.clock.advance(by: .seconds(1))
        fixture.store.appDidBecomeActive()
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 3)
        #expect(fixture.engine.syncCallCount == 0)
    }

    @Test
    @MainActor
    func twoActivationsInARowRunOneRefreshAtATime() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        let gate = OneShotGate()
        defer { gate.open() }
        fixture.engine.syncIfChangedGate = gate

        fixture.store.appDidBecomeActive()
        try await gate.waitUntilEntered()
        fixture.store.appDidBecomeActive()
        await Task.yield()
        #expect(gate.enteredCount == 1)
        gate.open()
        await fixture.store.settleAutomaticSync()

        #expect(gate.enteredCount == 1)
        #expect(fixture.engine.syncIfChangedCallCount == 1)
        #expect(!fixture.store.syncInProgress)
    }

    @Test
    @MainActor
    func activationWhileSignedOutDoesNothing() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        try await fixture.store.signOut()

        fixture.store.appDidBecomeActive()
        await fixture.store.settleAutomaticSync()

        #expect(fixture.store.status == .signedOut)
        #expect(fixture.engine.syncIfChangedCallCount == 0)
        #expect(fixture.engine.syncCallCount == 0)
        #expect(fixture.keychainBackend.itemCount == 0)
    }

    @Test
    @MainActor
    func activationDuringASuspendedBootstrapRefreshesOnceAfterItReturnsOnTheEngineItInstalled() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let bootstrapOpening = fixture.lockedOpening()
        let laterOpening = fixture.lockedOpening()
        let factoryGate = OneShotGate(holdsFirstPassOnly: true)
        defer { factoryGate.open() }
        let store = fixture.makeStore(opening: [bootstrapOpening, laterOpening], factoryGate: factoryGate)
        store.automaticSyncEnabled = true

        let bootstrap = Task { @MainActor in
            try await store.bootstrap()
        }
        try await factoryGate.waitUntilEntered()
        store.appDidBecomeActive()
        store.appDidBecomeActive()
        await store.settleAutomaticSync()
        #expect(factoryGate.enteredCount == 1)
        #expect(bootstrapOpening.syncIfChangedCallCount == 0)
        #expect(laterOpening.syncIfChangedCallCount == 0)

        factoryGate.open()
        try await bootstrap.value
        await store.settleAutomaticSync()

        #expect(store.status == .locked)
        #expect(factoryGate.enteredCount == 1)
        #expect(bootstrapOpening.syncIfChangedCallCount == 1)
        #expect(laterOpening.syncIfChangedCallCount == 0)
        try await store.unlockWithPassword("MasterPassword!2026")
        await store.settleAutomaticSync()
        #expect(store.items.map(\.id) == ["new"])
        #expect(try await store.sshPrivateKey(forItemId: "new") == "ssh-key-new")
        #expect(factoryGate.enteredCount == 1)
    }

    @Test
    @MainActor
    func activationAndUnlockDuringASuspendedBootstrapRefreshOnceAfterItReturnsOnTheEngineTheStoreHolds() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let bootstrapOpening = fixture.lockedOpening()
        let unlockOpening = fixture.lockedOpening()
        let factoryGate = OneShotGate(holdsFirstPassOnly: true)
        defer { factoryGate.open() }
        let store = fixture.makeStore(opening: [bootstrapOpening, unlockOpening], factoryGate: factoryGate)
        store.automaticSyncEnabled = true

        let bootstrap = Task { @MainActor in
            try await store.bootstrap()
        }
        try await factoryGate.waitUntilEntered()
        store.appDidBecomeActive()
        try await store.unlockWithPassword("MasterPassword!2026")
        store.appDidBecomeActive()
        await store.settleAutomaticSync()
        #expect(factoryGate.enteredCount == 2)
        #expect(bootstrapOpening.syncIfChangedCallCount == 0)
        #expect(unlockOpening.syncIfChangedCallCount == 0)

        factoryGate.open()
        try await bootstrap.value
        await store.settleAutomaticSync()

        #expect(bootstrapOpening.syncIfChangedCallCount == 1)
        #expect(unlockOpening.syncIfChangedCallCount == 0)
        #expect(factoryGate.enteredCount == 2)
        try await store.unlockWithPassword("MasterPassword!2026")
        await store.settleAutomaticSync()
        #expect(store.items.map(\.id) == ["new"])
        #expect(try await store.sshPrivateKey(forItemId: "new") == "ssh-key-new")
        #expect(unlockOpening.syncIfChangedCallCount == 0)
    }

    @Test
    @MainActor
    func bootstrapThatEndsLockedRefreshesOnceAfterItReturnsWithoutAnActivation() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let opening = fixture.lockedOpening()
        let factoryGate = OneShotGate()
        factoryGate.open()
        let store = fixture.makeStore(opening: [opening], factoryGate: factoryGate)
        store.automaticSyncEnabled = true

        try await store.bootstrap()
        #expect(opening.syncIfChangedCallCount == 0)
        await store.settleAutomaticSync()

        #expect(store.status == .locked)
        #expect(store.items.isEmpty)
        #expect(opening.syncIfChangedCallCount == 1)
        #expect(opening.syncCallCount == 0)
        #expect(store.lastSyncAt == AutomaticSyncFixture.lastSyncOrigin)
    }

    @Test
    @MainActor
    func bootstrapThatEndsUnlockedRefreshesOnceAfterItReturns() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let opening = fixture.lockedOpening()
        opening.currentStatus = .unlocked
        let factoryGate = OneShotGate()
        factoryGate.open()
        let store = fixture.makeStore(opening: [opening], factoryGate: factoryGate)
        store.automaticSyncEnabled = true

        try await store.bootstrap()
        await store.settleAutomaticSync()

        #expect(store.status == .unlocked)
        #expect(opening.syncIfChangedCallCount == 1)
        #expect(opening.syncCallCount == 0)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func activationBeforeBootstrapLeavesOneRefreshAfterBootstrapReturns() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let opening = fixture.lockedOpening()
        let factoryGate = OneShotGate()
        factoryGate.open()
        let store = fixture.makeStore(opening: [opening], factoryGate: factoryGate)
        store.automaticSyncEnabled = true

        store.appDidBecomeActive()
        await store.settleAutomaticSync()
        #expect(factoryGate.enteredCount == 0)
        try await store.bootstrap()
        await store.settleAutomaticSync()

        #expect(store.status == .locked)
        #expect(opening.syncIfChangedCallCount == 1)
    }

    @Test
    @MainActor
    func activationDuringASuspendedBootstrapAndAnUnlockRightAfterItRefreshOnceOnTheEngineTheStoreHolds() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = AutomaticSyncFixture(userDefaults: defaults)
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let bootstrapOpening = fixture.lockedOpening()
        let laterOpening = fixture.lockedOpening()
        let refreshGate = OneShotGate()
        defer { refreshGate.open() }
        bootstrapOpening.syncIfChangedGate = refreshGate
        let factoryGate = OneShotGate(holdsFirstPassOnly: true)
        defer { factoryGate.open() }
        let store = fixture.makeStore(opening: [bootstrapOpening, laterOpening], factoryGate: factoryGate)
        store.automaticSyncEnabled = true

        let bootstrap = Task { @MainActor in
            try await store.bootstrap()
        }
        try await factoryGate.waitUntilEntered()
        store.appDidBecomeActive()
        await store.settleAutomaticSync()
        #expect(refreshGate.enteredCount == 0)

        factoryGate.open()
        try await bootstrap.value
        try await store.unlockWithBiometrics()
        store.appDidBecomeActive()
        try await refreshGate.waitUntilEntered()
        refreshGate.open()
        await store.settleAutomaticSync()

        #expect(store.status == .unlocked)
        #expect(refreshGate.enteredCount == 1)
        #expect(bootstrapOpening.syncIfChangedCallCount == 1)
        #expect(laterOpening.syncIfChangedCallCount == 0)
        #expect(factoryGate.enteredCount == 1)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func bootstrapThatEndsSignedOutDoesNotRefresh() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let opening = fixture.lockedOpening()
        opening.currentStatus = .signedOut
        let factoryGate = OneShotGate()
        factoryGate.open()
        let store = fixture.makeStore(opening: [opening], factoryGate: factoryGate)
        store.automaticSyncEnabled = true

        store.appDidBecomeActive()
        try await store.bootstrap()
        await store.settleAutomaticSync()

        #expect(store.status == .signedOut)
        #expect(factoryGate.enteredCount == 1)
        #expect(opening.syncIfChangedCallCount == 0)
        #expect(opening.syncCallCount == 0)
    }

    @Test
    @MainActor
    func bootstrapOfAStoreThatHasNotOptedInDoesNotRefresh() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let opening = fixture.lockedOpening()
        let factoryGate = OneShotGate()
        factoryGate.open()
        let store = fixture.makeStore(opening: [opening], factoryGate: factoryGate)

        try await store.bootstrap()
        await store.settleAutomaticSync()

        #expect(!store.automaticSyncEnabled)
        #expect(store.status == .locked)
        #expect(opening.syncIfChangedCallCount == 0)
        #expect(opening.syncCallCount == 0)
    }

    @Test
    @MainActor
    func periodicRefreshRunsOnlyWhileUnlockedAndStopsAfterLockAndSignOut() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 1)

        try await fixture.clock.waitForPendingSleepers(1)
        fixture.clock.advance(by: VaultStore.automaticSyncInterval)
        try await fixture.clock.waitForPendingSleepers(1)
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 2)

        try await fixture.store.lock()
        try await fixture.clock.waitForPendingSleepers(0)
        fixture.clock.advance(by: VaultStore.automaticSyncInterval * 3)
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 2)

        try await fixture.store.unlockWithBiometrics()
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 3)
        try await fixture.clock.waitForPendingSleepers(1)
        fixture.clock.advance(by: VaultStore.automaticSyncInterval)
        try await fixture.clock.waitForPendingSleepers(1)
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 4)

        try await fixture.store.signOut()
        try await fixture.clock.waitForPendingSleepers(0)
        fixture.clock.advance(by: VaultStore.automaticSyncInterval * 3)
        await fixture.store.settleAutomaticSync()
        #expect(fixture.store.status == .signedOut)
        #expect(fixture.engine.syncIfChangedCallCount == 4)
        #expect(fixture.engine.syncCallCount == 0)
    }

    @Test
    @MainActor
    func automaticRefreshesNeverPostponeTheIdleAutoLock() async throws {
        let fixture = AutomaticSyncFixture(idleAutoLockTimeoutSeconds: 45 * 60)
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 1)
        let resetsAfterUnlock = fixture.store.idleTimerResetCount

        try await fixture.clock.waitForPendingSleepers(2)
        fixture.clock.advance(by: .seconds(30 * 60))
        try await fixture.clock.waitForPendingSleepers(2)
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 2)

        fixture.clock.advance(by: .seconds(60))
        fixture.store.appDidBecomeActive()
        await fixture.store.settleAutomaticSync()
        #expect(fixture.engine.syncIfChangedCallCount == 3)
        #expect(fixture.store.idleTimerResetCount == resetsAfterUnlock)

        fixture.clock.advance(by: .seconds(14 * 60 - 1))
        #expect(fixture.store.status == .unlocked)
        fixture.clock.advance(by: .seconds(1))
        _ = try await eventually { fixture.store.status == .locked ? true : nil }
        #expect(fixture.store.items.isEmpty)
        #expect(fixture.store.idleTimerResetCount == resetsAfterUnlock)
    }

    @Test
    @MainActor
    func automaticRefreshSettlingAnAbandonedPasskeyDoesNotRearmTheIdleAutoLock() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = AutomaticSyncFixture(idleAutoLockTimeoutSeconds: 45 * 60, userDefaults: defaults)
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        let userHandle = Data("user-1".utf8)
        let ticket = fixture.store.beginPasskeyRegistration(userHandle: userHandle, attachesToExistingItem: false)
        PasskeyRegistrationLedger(defaults: defaults).markAbandoned(fingerprint: ticket.fingerprint, credentialIdRaw: nil)
        fixture.engine.storedItems = [
            makeAbandonedPasskeyItem(
                userHandle: AutoFillCredentialMapper.encodeBase64Url(userHandle),
                creationDate: ticket.creationDate
            ),
        ]
        fixture.store.automaticSyncEnabled = true
        let gate = OneShotGate()
        fixture.engine.syncIfChangedGate = gate

        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        let resetsAfterUnlock = fixture.store.idleTimerResetCount
        gate.open()
        await fixture.store.settleAutomaticSync()

        #expect(fixture.engine.syncIfChangedCallCount == 1)
        #expect(fixture.engine.storedItems.isEmpty)
        #expect(PasskeyRegistrationLedger(defaults: defaults).records.isEmpty)
        #expect(fixture.store.idleTimerResetCount == resetsAfterUnlock)
    }

    @Test
    @MainActor
    func optingOutDropsAnAutomaticRefreshQueuedBehindAnInFlightOne() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        let gate = OneShotGate()
        fixture.engine.syncIfChangedGate = gate
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        try await gate.waitUntilEntered()
        try await fixture.store.lock()
        try await fixture.store.unlockWithPassword("MasterPassword!2026")

        fixture.store.automaticSyncEnabled = false
        gate.open()
        await fixture.store.settleAutomaticSync()

        #expect(fixture.store.status == .unlocked)
        #expect(gate.enteredCount == 1)
        #expect(fixture.engine.syncIfChangedCallCount == 1)
    }

    @Test
    @MainActor
    func automaticRefreshFinishingAfterLockLeavesTheVaultLocked() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        fixture.engine.serverItems = [makeLogin("new")]
        let gate = OneShotGate()
        fixture.engine.syncIfChangedGate = gate
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        try await gate.waitUntilEntered()

        try await fixture.store.lock()
        gate.open()
        await fixture.store.settleAutomaticSync()

        #expect(fixture.store.status == .locked)
        #expect(fixture.store.items.isEmpty)
        #expect(fixture.store.watchtowerReport == nil)
        #expect(fixture.engine.status() == .locked)
    }

    @Test
    @MainActor
    func automaticRefreshFinishingAfterSignOutLeavesTheStoreSignedOut() async throws {
        let fixture = AutomaticSyncFixture()
        defer { fixture.cleanUp() }
        try await fixture.signInAndLock()
        fixture.store.automaticSyncEnabled = true
        fixture.engine.serverItems = [makeLogin("new")]
        let gate = OneShotGate()
        fixture.engine.syncIfChangedGate = gate
        try await fixture.store.unlockWithPassword("MasterPassword!2026")
        try await gate.waitUntilEntered()

        try await fixture.store.signOut()
        gate.open()
        await fixture.store.settleAutomaticSync()

        #expect(fixture.store.status == .signedOut)
        #expect(fixture.store.items.isEmpty)
        #expect(fixture.store.lastSyncAt == nil)
        #expect(fixture.keychainBackend.itemCount == 0)
    }
}

private func makeLogin(_ id: String) -> FfiVaultItem {
    FfiVaultItem(
        id: id,
        organizationId: nil,
        folderId: nil,
        cipherType: .login,
        name: id,
        notes: nil,
        favorite: false,
        reprompt: nil,
        fields: [],
        login: FfiVaultLogin(
            username: "alice",
            password: "password-\(id)",
            totp: nil,
            uris: [],
            passwordRevisionDate: nil,
            fido2Credentials: []
        ),
        secureNote: nil,
        card: nil,
        identity: nil,
        sshKey: nil,
        passwordHistory: [],
        collectionIds: [],
        revisionDate: nil,
        creationDate: nil,
        deletedDate: nil
    )
}

private func makeAbandonedPasskeyItem(userHandle: String, creationDate: String) -> FfiVaultItem {
    FfiVaultItem(
        id: "abandoned-passkey",
        organizationId: nil,
        folderId: nil,
        cipherType: .login,
        name: "example.com",
        notes: nil,
        favorite: false,
        reprompt: nil,
        fields: [],
        login: FfiVaultLogin(
            username: "alice",
            password: nil,
            totp: nil,
            uris: [],
            passwordRevisionDate: nil,
            fido2Credentials: [
                FfiVaultFido2Credential(
                    credentialId: nil,
                    keyType: "public-key",
                    keyAlgorithm: "ECDSA",
                    keyCurve: "P-256",
                    keyValue: "dGVzdC1rZXk",
                    rpId: "example.com",
                    userHandle: userHandle,
                    userName: "alice",
                    counter: "0",
                    rpName: "example.com",
                    userDisplayName: nil,
                    discoverable: "true",
                    creationDate: creationDate
                ),
            ]
        ),
        secureNote: nil,
        card: nil,
        identity: nil,
        sshKey: nil,
        passwordHistory: [],
        collectionIds: [],
        revisionDate: nil,
        creationDate: nil,
        deletedDate: nil
    )
}
