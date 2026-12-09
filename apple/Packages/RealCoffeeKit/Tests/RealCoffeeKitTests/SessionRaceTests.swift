import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct SessionRaceTests {
    private static let refreshedSession = FfiSessionTokens(
        accessToken: "access-token-2",
        tokenType: "Bearer",
        refreshToken: "refresh-token-2",
        twoFactorToken: nil
    )

    private static func newLogin() -> NewFfiVaultItem {
        NewFfiVaultItem(
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: "Saved after lock",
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
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil
        )
    }

    @Test
    @MainActor
    func aWriteOvertakenByALockAndTheNextUnlockNeverReachesTheEngine() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = fixture.makeStore(engine: engine)
        try await fixture.signIn(store)

        let sessionProbe = OneShotGate()
        engine.holdNextSessionExport(at: sessionProbe)
        let write = Task { @MainActor in
            try await store.createItem(Self.newLogin())
        }
        try await sessionProbe.waitUntilEntered()
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        let notYetLoaded = SessionHarness.secretItem()
        engine.storedItems.append(notYetLoaded)
        sessionProbe.open()

        await #expect(throws: FfiError.VaultLocked) {
            try await write.value
        }
        #expect(engine.createItemCallCount == 0)
        #expect(store.status == .unlocked)
        #expect(!store.items.contains(notYetLoaded))
    }

    @Test
    @MainActor
    func aWritePastTheSwiftCheckAndOvertakenByALockAndTheNextUnlockIsRefusedByTheEngine() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = fixture.makeStore(engine: engine)
        try await fixture.signIn(store)
        let itemsBefore = engine.storedItems

        let engineCall = OneShotGate()
        engine.createItemGate = engineCall
        let write = Task { @MainActor in
            try await store.createItem(Self.newLogin())
        }
        try await engineCall.waitUntilEntered()
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        let notYetLoaded = SessionHarness.secretItem()
        engine.storedItems.append(notYetLoaded)
        engineCall.open()

        await #expect(throws: FfiError.VaultLocked) {
            try await write.value
        }
        #expect(engine.storedItems == itemsBefore + [notYetLoaded])
        #expect(store.status == .unlocked)
        #expect(!store.items.contains(notYetLoaded))
    }

    @Test
    @MainActor
    func signOutBetweenATokenExportAndItsSaveLeavesNoSessionTokens() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = fixture.makeStore(engine: engine)
        try await fixture.signIn(store)

        engine.sessionRefreshedByWrites = Self.refreshedSession
        let refreshedExport = OneShotGate()
        engine.holdNextSessionExport(at: refreshedExport) { $0 == Self.refreshedSession }
        let write = Task { @MainActor in
            try await store.createItem(Self.newLogin())
        }
        try await refreshedExport.waitUntilEntered()
        try await store.signOut()
        refreshedExport.open()
        _ = try? await write.value
        await store.settleBiometricKeyOperations()

        #expect(store.status == .signedOut)
        #expect(try store.keychainStore.loadSessionTokens() == nil)
    }

    @Test
    @MainActor
    func aLockBetweenATokenExportAndItsSaveKeepsTheRefreshedTokens() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = fixture.makeStore(engine: engine)
        try await fixture.signIn(store)

        engine.sessionRefreshedByWrites = Self.refreshedSession
        let refreshedExport = OneShotGate()
        engine.holdNextSessionExport(at: refreshedExport) { $0 == Self.refreshedSession }
        let write = Task { @MainActor in
            try await store.createItem(Self.newLogin())
        }
        try await refreshedExport.waitUntilEntered()
        try await store.lock()
        refreshedExport.open()
        _ = try? await write.value

        #expect(store.status == .locked)
        #expect(try store.keychainStore.loadSessionTokens() == Self.refreshedSession)
    }

    @Test
    @MainActor
    func signOutDuringSignInLeavesNoPersistedAccount() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }

        let engine = MockVaultEngine()
        let gate = OneShotGate()
        engine.signInGate = gate
        let store = fixture.makeStore(engine: engine)

        let signIn = Task { @MainActor in
            try await store.signIn(
                baseUrl: "https://vault.example",
                email: "alice@example.com",
                masterPassword: "MasterPassword!2026"
            )
        }
        try await gate.waitUntilEntered()
        try await store.signOut()
        gate.open()
        _ = try? await signIn.value
        await store.settleBiometricKeyOperations()

        #expect(store.status == .signedOut)
        #expect(try store.keychainStore.loadAccountMetadata() == nil)
        #expect(try store.keychainStore.loadSessionTokens() == nil)
        #expect(!(try store.keychainStore.hasUserKey()))
    }

    @Test
    @MainActor
    func lockDuringEngineResolutionPreventsPasswordUnlock() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }

        let engine = MockVaultEngine()
        let first = fixture.makeStore(engine: engine)
        try await fixture.signIn(first)
        try await first.lock()

        let gate = OneShotGate()
        let second = fixture.makeStore(engine: engine, factoryGate: gate)
        let unlock = Task { @MainActor in
            try await second.unlockWithPassword("MasterPassword!2026")
        }
        try await gate.waitUntilEntered()
        try await second.lock()
        gate.open()
        try await unlock.value

        #expect(second.status != .unlocked)
        #expect(second.items.isEmpty)
    }

    @Test
    @MainActor
    func lockCompletesWhileMoreKeychainReadsAreBlockedThanThereAreCores() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let store = fixture.makeStore()
        try await fixture.signIn(store)
        try await store.lock()

        let touchID = OneShotGate()
        let reachGate = Watchdog(after: 60) { touchID.open() }
        defer {
            reachGate.cancel()
            touchID.open()
        }
        fixture.keychainBackend.authenticationGate = { touchID.pass() }
        let blocked = ProcessInfo.processInfo.activeProcessorCount
        let unlocks = (0..<blocked).map { _ in
            Task { @MainActor in try? await store.unlockWithBiometrics() }
        }
        try await touchID.waitUntilEntered(count: blocked)
        try #require(!reachGate.cancel())

        let lockWatchdog = Watchdog(after: 300) { touchID.open() }
        try await store.lock()
        let lockNeededTheWatchdog = lockWatchdog.cancel()
        #expect(!lockNeededTheWatchdog)

        touchID.open()
        for unlock in unlocks {
            _ = await unlock.value
        }
        #expect(store.status == .locked)
    }

    @Test
    @MainActor
    func lockCompletesWhileMoreKeySavesAreBlockedThanThereAreCores() async throws {
        let blocked = ProcessInfo.processInfo.activeProcessorCount
        let fixtures = (0..<blocked).map { _ in SharedStoreFixture() }
        defer { fixtures.forEach { $0.tearDown() } }
        var stores: [VaultStore] = []
        for fixture in fixtures {
            fixture.defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
            let store = fixture.makeStore()
            try await fixture.signIn(store)
            stores.append(store)
        }

        let keySave = ControlledSaveGate()
        let reachGate = Watchdog(after: 60) { keySave.releaseAll() }
        defer {
            reachGate.cancel()
            keySave.releaseAll()
        }
        for (fixture, store) in zip(fixtures, stores) {
            fixture.keychainBackend.saveGate = { keySave.enter($0) }
            store.allowDevicePasscodeFallback = false
        }
        _ = try await eventually { keySave.enteredCount >= blocked ? true : nil }
        try #require(!reachGate.cancel())

        let lockWatchdog = Watchdog(after: 300) { keySave.releaseAll() }
        try await stores[0].lock()
        let lockNeededTheWatchdog = lockWatchdog.cancel()
        #expect(!lockNeededTheWatchdog)

        keySave.releaseAll()
        for store in stores {
            await store.settleBiometricKeyOperations()
        }
        #expect(stores[0].status == .locked)
    }

    @Test
    @MainActor
    func lockDuringEngineResolutionPreventsBiometricUnlock() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }

        let engine = MockVaultEngine()
        let first = fixture.makeStore(engine: engine)
        try await fixture.signIn(first)
        try await first.lock()

        let gate = OneShotGate()
        let second = fixture.makeStore(engine: engine, factoryGate: gate)
        let unlock = Task { @MainActor in
            try await second.unlockWithBiometrics()
        }
        try await gate.waitUntilEntered()
        try await second.lock()
        gate.open()
        try await unlock.value

        #expect(second.status != .unlocked)
        #expect(second.items.isEmpty)
    }
}
