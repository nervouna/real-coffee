import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct SessionRaceTests {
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
        let watchdog = Watchdog(after: 10) { touchID.open() }
        fixture.keychainBackend.authenticationGate = { touchID.pass() }
        let blocked = ProcessInfo.processInfo.activeProcessorCount
        let unlocks = (0..<blocked).map { _ in
            Task { @MainActor in try? await store.unlockWithBiometrics() }
        }
        try await touchID.waitUntilEntered(count: blocked)

        try await store.lock()
        #expect(!watchdog.fired)

        watchdog.cancel()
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
            let store = fixture.makeStore()
            try await fixture.signIn(store)
            stores.append(store)
        }

        let keySave = ControlledSaveGate()
        let watchdog = Watchdog(after: 10) { keySave.releaseAll() }
        for (fixture, store) in zip(fixtures, stores) {
            fixture.keychainBackend.saveGate = { keySave.enter($0) }
            store.allowDevicePasscodeFallback = false
        }
        _ = try await eventually { keySave.enteredCount >= blocked ? true : nil }

        try await stores[0].lock()
        #expect(!watchdog.fired)

        watchdog.cancel()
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
