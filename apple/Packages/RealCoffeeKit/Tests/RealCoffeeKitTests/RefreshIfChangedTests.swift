import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct RefreshIfChangedTests {
    private static let masterPassword = "MasterPassword!2026"

    private static func login(_ id: String) -> FfiVaultItem {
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

    @MainActor
    private static func lockedStore(
        _ fixture: SharedStoreFixture,
        engine: MockVaultEngine
    ) async throws -> VaultStore {
        engine.storedItems = [login("old")]
        let store = fixture.makeStore(engine: engine)
        try await fixture.signIn(store)
        try await store.lock()
        await store.settleBiometricKeyOperations()
        return store
    }

    @MainActor
    private static func unlockedStore(
        _ fixture: SharedStoreFixture,
        engine: MockVaultEngine
    ) async throws -> VaultStore {
        engine.storedItems = [login("old")]
        let store = fixture.makeStore(engine: engine)
        try await fixture.signIn(store)
        return store
    }

    @Test
    @MainActor
    func aRefreshOnALockedStoreSyncsAChangeAndTheNextUnlockShowsIt() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.lockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]

        let synced = try await store.refreshIfChanged()

        #expect(synced)
        #expect(store.status == .locked)
        #expect(store.items.isEmpty)
        #expect(store.lastSyncAt == Date(timeIntervalSince1970: 1_765_000_000))
        try await store.unlockWithPassword(Self.masterPassword)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshThatLandsAfterTheUnlockReadItsSnapshotStillLeavesTheStoredItems() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.lockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let snapshotRead = OneShotGate()
        engine.holdNextListFolders(at: snapshotRead)

        let unlock = Task { @MainActor in
            try await store.unlockWithPassword(Self.masterPassword)
        }
        try await snapshotRead.waitUntilEntered()
        let synced = try await store.refreshIfChanged()
        snapshotRead.open()
        try await unlock.value

        #expect(synced)
        #expect(store.status == .unlocked)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshThatLandsBeforeAHeldUnlockReadsItsSnapshotLeavesTheStoredItems() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.lockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let unlockGate = OneShotGate()
        engine.unlockGate = unlockGate

        let unlock = Task { @MainActor in
            try await store.unlockWithPassword(Self.masterPassword)
        }
        try await unlockGate.waitUntilEntered()
        let synced = try await store.refreshIfChanged()
        unlockGate.open()
        try await unlock.value

        #expect(synced)
        #expect(store.status == .unlocked)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshThatLandsAfterABiometricUnlockReadItsSnapshotStillLeavesTheStoredItems() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.lockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let snapshotRead = OneShotGate()
        engine.holdNextListFolders(at: snapshotRead)

        let unlock = Task { @MainActor in
            try await store.unlockWithBiometrics()
        }
        try await snapshotRead.waitUntilEntered()
        let synced = try await store.refreshIfChanged()
        snapshotRead.open()
        try await unlock.value

        #expect(synced)
        #expect(store.status == .unlocked)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshStartedBeforeALockLandingAfterTheNextUnlockLeavesTheStoredItems() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let gate = OneShotGate()
        engine.syncIfChangedGate = gate

        let refresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await gate.waitUntilEntered()
        try await store.lock()
        try await store.unlockWithPassword(Self.masterPassword)
        #expect(store.items.map(\.id) == ["old"])
        gate.open()
        _ = try? await refresh.value

        #expect(store.status == .unlocked)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshDuringASyncThrowsSyncAlreadyInProgressAndCallsNothing() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        let gate = OneShotGate()
        engine.syncGate = gate

        let sync = Task { @MainActor in
            try await store.sync()
        }
        try await gate.waitUntilEntered()
        await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
            try await store.refreshIfChanged()
        }
        gate.open()
        _ = try await sync.value

        #expect(engine.syncIfChangedCallCount == 0)
    }

    @Test
    @MainActor
    func anUnchangedAnswerStillShowsWhatAnotherStoreSyncedIntoSharedStorage() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let first = try await Self.unlockedStore(fixture, engine: engine)
        let second = fixture.makeStore(engine: engine)
        try await second.bootstrap()
        #expect(second.items.map(\.id) == ["old"])
        engine.serverItems = [Self.login("new")]

        let firstSynced = try await first.refreshIfChanged()
        let secondSynced = try await second.refreshIfChanged()

        #expect(firstSynced)
        #expect(!secondSynced)
        #expect(second.status == .unlocked)
        #expect(second.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshFinishingAfterALockLeavesTheStoreLockedWithNoItems() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let gate = OneShotGate()
        engine.syncIfChangedGate = gate

        let refresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await gate.waitUntilEntered()
        try await store.lock()
        gate.open()
        _ = try? await refresh.value

        #expect(store.status == .locked)
        #expect(store.items.isEmpty)
        #expect(store.deletedItems.isEmpty)
        #expect(store.folders.isEmpty)
        #expect(store.watchtowerReport == nil)
        #expect(engine.status() == .locked)
        try await store.unlockWithPassword(Self.masterPassword)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshFinishingAfterASignOutWritesNothingToMemoryOrTheKeychain() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let gate = OneShotGate()
        engine.syncIfChangedGate = gate
        let tokenSave = OneShotGate()

        let refresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await gate.waitUntilEntered()
        engine.holdNextSessionExport(at: tokenSave)
        gate.open()
        try await tokenSave.waitUntilEntered()
        try await store.signOut()
        tokenSave.open()
        _ = try? await refresh.value

        #expect(store.status == .signedOut)
        #expect(store.items.isEmpty)
        #expect(store.profile == nil)
        #expect(store.lastSyncAt == nil)
        #expect(store.email == nil)
        #expect(try store.keychainStore.loadSessionTokens() == nil)
        #expect(try store.keychainStore.loadAccountMetadata() == nil)
    }

    @Test
    @MainActor
    func aSignInAfterASignOutNeitherWaitsForNorIsChangedByTheEndedSessionsRefresh() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        let oldRefreshGate = OneShotGate()
        defer { oldRefreshGate.open() }
        engine.syncIfChangedGate = oldRefreshGate

        let oldRefresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await oldRefreshGate.waitUntilEntered()
        try await store.signOut()
        engine.storedItems = [Self.login("fresh")]
        let watchdog = Watchdog(after: 60) { oldRefreshGate.open() }
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: Self.masterPassword,
            syncAfterSignIn: true
        )
        let signInWaited = watchdog.cancel()
        await store.settleBiometricKeyOperations()

        #expect(!signInWaited)
        #expect(store.status == .unlocked)
        #expect(store.items.map(\.id) == ["fresh"])
        #expect(engine.syncCallCount == 1)
        let newer = FfiSessionTokens(
            accessToken: "access-token-new-session",
            tokenType: "Bearer",
            refreshToken: "refresh-token-new-session",
            twoFactorToken: nil
        )
        try store.keychainStore.saveSessionTokens(newer)
        let items = store.items.map(\.id)
        let lastSyncAt = store.lastSyncAt
        let profile = store.profile
        let metadata = try store.keychainStore.loadAccountMetadata()
        engine.storedItems = [Self.login("stale")]
        engine.storedLastSyncAtMs = 1
        engine.storedProfile = nil

        oldRefreshGate.open()
        _ = try? await oldRefresh.value

        #expect(store.items.map(\.id) == items)
        #expect(store.lastSyncAt == lastSyncAt)
        #expect(store.profile == profile)
        #expect(!store.syncInProgress)
        #expect(try store.keychainStore.loadSessionTokens() == newer)
        #expect(try store.keychainStore.loadAccountMetadata() == metadata)
    }

    @Test
    @MainActor
    func anEndedSessionsRefreshEndingMidwayThroughTheNextSessionsRefreshNeitherFreesNorClearsIt() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        let oldRefreshGate = OneShotGate()
        let newRefreshGate = OneShotGate()
        defer {
            oldRefreshGate.open()
            newRefreshGate.open()
        }
        engine.syncIfChangedGate = oldRefreshGate

        let oldRefresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await oldRefreshGate.waitUntilEntered()
        try await store.signOut()
        try await fixture.signIn(store)
        engine.syncIfChangedGate = newRefreshGate
        let newRefresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await newRefreshGate.waitUntilEntered()
        oldRefreshGate.open()
        _ = try? await oldRefresh.value

        try #require(store.syncInProgress)
        await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
            try await store.refreshIfChanged()
        }
        let watchdog = Watchdog(after: 0.3) { newRefreshGate.open() }
        defer { watchdog.cancel() }
        _ = try await store.sync()

        #expect(try await newRefresh.value == false)
        #expect(engine.syncIfChangedCallCount == 2)
        #expect(engine.syncCallCount == 1)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func aManualSyncWaitingOnARefreshWhenTheSessionEndsDoesNotSyncInTheNextSession() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        let oldRefreshGate = OneShotGate()
        defer { oldRefreshGate.open() }
        engine.syncIfChangedGate = oldRefreshGate

        let oldRefresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await oldRefreshGate.waitUntilEntered()
        let waitingSync = Task { @MainActor in
            try await store.sync()
        }
        await Task.yield()
        try await store.signOut()
        try await fixture.signIn(store)
        oldRefreshGate.open()
        _ = try? await oldRefresh.value

        await #expect(throws: FfiError.SignedOut) {
            try await waitingSync.value
        }
        #expect(engine.syncCallCount == 0)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func aSignOutWhileARefreshOpensTheEngineLeavesTheStoreSignedOut() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        _ = try await Self.unlockedStore(fixture, engine: engine)
        let factoryGate = OneShotGate()
        defer { factoryGate.open() }
        let store = fixture.makeStore(engine: engine, factoryGate: factoryGate)

        let refresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await factoryGate.waitUntilEntered()
        try await store.signOut()
        factoryGate.open()

        await #expect(throws: FfiError.SignedOut) {
            try await refresh.value
        }
        #expect(store.status == .signedOut)
        #expect(store.email == nil)
        #expect(!store.syncInProgress)
        #expect(engine.syncIfChangedCallCount == 0)
    }

    @Test
    @MainActor
    func aRefreshStartedWhileAnotherOpensTheEngineIsRefusedAndTheEngineSeesOneRefresh() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        _ = try await Self.unlockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let factoryGate = OneShotGate()
        defer { factoryGate.open() }
        let store = fixture.makeStore(engine: engine, factoryGate: factoryGate)

        let first = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await factoryGate.waitUntilEntered()
        let watchdog = Watchdog(after: 60) { factoryGate.open() }
        await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
            try await store.refreshIfChanged()
        }
        let refusalWaited = watchdog.cancel()
        factoryGate.open()

        #expect(try await first.value)
        #expect(!refusalWaited)
        #expect(factoryGate.enteredCount == 1)
        #expect(engine.syncIfChangedCallCount == 1)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func aManualSyncStartedWhileARefreshOpensTheEngineWaitsForItAfterARefusedRefreshAndThenSyncsOnce() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        _ = try await Self.unlockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let factoryGate = OneShotGate()
        defer { factoryGate.open() }
        let store = fixture.makeStore(engine: engine, factoryGate: factoryGate)

        let first = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await factoryGate.waitUntilEntered()
        let refusalWatchdog = Watchdog(after: 60) { factoryGate.open() }
        await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
            try await store.refreshIfChanged()
        }
        let refusalWaited = refusalWatchdog.cancel()
        let watchdog = Watchdog(after: 0.3) { factoryGate.open() }
        defer { watchdog.cancel() }
        let summary = try await store.sync()

        #expect(try await first.value)
        #expect(!refusalWaited)
        #expect(summary.ciphers == 1)
        #expect(engine.syncIfChangedCallCount == 1)
        #expect(engine.syncCallCount == 1)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func aRefreshStartedWhileAManualSyncOpensTheEngineIsRefusedAndCallsNothing() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        _ = try await Self.unlockedStore(fixture, engine: engine)
        let factoryGate = OneShotGate()
        defer { factoryGate.open() }
        let store = fixture.makeStore(engine: engine, factoryGate: factoryGate)

        let sync = Task { @MainActor in
            try await store.sync()
        }
        try await factoryGate.waitUntilEntered()
        let watchdog = Watchdog(after: 60) { factoryGate.open() }
        await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
            try await store.refreshIfChanged()
        }
        let refusalWaited = watchdog.cancel()
        factoryGate.open()
        _ = try await sync.value

        #expect(!refusalWaited)
        #expect(factoryGate.enteredCount == 1)
        #expect(engine.syncIfChangedCallCount == 0)
        #expect(engine.syncCallCount == 1)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func aRefreshWhoseEngineOpeningOutlivesASignOutAndASignInLeavesTheNextSessionFreeToSync() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        _ = try await Self.unlockedStore(fixture, engine: engine)
        let factoryGate = OneShotGate(holdsFirstPassOnly: true)
        defer { factoryGate.open() }
        let store = fixture.makeStore(engine: engine, factoryGate: factoryGate)

        let oldRefresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await factoryGate.waitUntilEntered()
        try await store.signOut()
        try await fixture.signIn(store)
        factoryGate.open()

        await #expect(throws: FfiError.SignedOut) {
            try await oldRefresh.value
        }
        #expect(!store.syncInProgress)
        _ = try await store.sync()
        #expect(engine.syncIfChangedCallCount == 0)
        #expect(engine.syncCallCount == 1)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func aRefreshWhoseEngineOpeningEndsDuringTheNextSessionsRefreshDoesNotFreeIt() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        _ = try await Self.unlockedStore(fixture, engine: engine)
        let factoryGate = OneShotGate(holdsFirstPassOnly: true)
        let newRefreshGate = OneShotGate()
        defer {
            factoryGate.open()
            newRefreshGate.open()
        }
        let store = fixture.makeStore(engine: engine, factoryGate: factoryGate)

        let oldRefresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await factoryGate.waitUntilEntered()
        try await store.signOut()
        try await fixture.signIn(store)
        engine.syncIfChangedGate = newRefreshGate
        let newRefresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await newRefreshGate.waitUntilEntered()
        factoryGate.open()
        await #expect(throws: FfiError.SignedOut) {
            try await oldRefresh.value
        }

        try #require(store.syncInProgress)
        await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
            try await store.refreshIfChanged()
        }
        newRefreshGate.open()
        _ = try await newRefresh.value
        #expect(engine.syncIfChangedCallCount == 1)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func anUnlockReturnsWhileARefreshHangs() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.lockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let gate = OneShotGate()
        engine.syncIfChangedGate = gate

        let refresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await gate.waitUntilEntered()
        let watchdog = Watchdog(after: 60) { gate.open() }
        try await store.unlockWithPassword(Self.masterPassword)
        let unlockWaited = watchdog.cancel()

        #expect(!unlockWaited)
        #expect(store.status == .unlocked)
        #expect(store.items.map(\.id) == ["old"])
        gate.open()
        #expect(try await refresh.value)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aManualSyncStartedDuringARefreshWaitsForItAndThenSyncs() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.serverItems = [Self.login("new")]
        let gate = OneShotGate()
        engine.syncIfChangedGate = gate

        let refresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await gate.waitUntilEntered()
        let watchdog = Watchdog(after: 0.3) { gate.open() }
        defer { watchdog.cancel() }
        let summary = try await store.sync()

        #expect(try await refresh.value)
        #expect(summary.ciphers == 1)
        #expect(engine.syncIfChangedCallCount == 1)
        #expect(engine.syncCallCount == 1)
        #expect(!store.syncInProgress)
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test
    @MainActor
    func aRefreshWhileSignedOutThrowsAndCallsNothing() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = fixture.makeStore(engine: engine)
        try await store.bootstrap()

        await #expect(throws: FfiError.SignedOut) {
            try await store.refreshIfChanged()
        }
        #expect(engine.syncIfChangedCallCount == 0)
        #expect(engine.syncCallCount == 0)
        #expect(engine.attachSessionCalls.isEmpty)
        #expect(store.status == .signedOut)
    }

    @Test
    @MainActor
    func aRefreshUsesNewerSessionTokensAnotherProcessStoredInTheKeychain() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.lockedStore(fixture, engine: engine)
        let newer = FfiSessionTokens(
            accessToken: "access-token-2",
            tokenType: "Bearer",
            refreshToken: "refresh-token-2",
            twoFactorToken: nil
        )
        try store.keychainStore.saveSessionTokens(newer)

        _ = try await store.refreshIfChanged()

        #expect(engine.sessionTokensSeenBySyncIfChanged == [newer])
        #expect(try store.keychainStore.loadSessionTokens() == newer)
    }

    @Test
    @MainActor
    func aRefreshNeverAdoptsSessionTokensStoredForAnotherAccount() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.lockedStore(fixture, engine: engine)
        let original = try #require(try store.keychainStore.loadSessionTokens())
        let foreign = FfiSessionTokens(
            accessToken: "access-token-bob",
            tokenType: "Bearer",
            refreshToken: "refresh-token-bob",
            twoFactorToken: nil
        )
        try store.keychainStore.saveAccountMetadata(
            KeychainAccountMetadata(baseUrl: "https://vault.example", email: "bob@example.com", deviceId: "device-bob")
        )
        try store.keychainStore.saveSessionTokens(foreign)

        _ = try await store.refreshIfChanged()

        #expect(engine.sessionTokensSeenBySyncIfChanged == [original])
        #expect(!engine.attachSessionCalls.contains(foreign))
    }
}
