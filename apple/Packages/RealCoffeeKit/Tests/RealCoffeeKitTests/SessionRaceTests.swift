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
