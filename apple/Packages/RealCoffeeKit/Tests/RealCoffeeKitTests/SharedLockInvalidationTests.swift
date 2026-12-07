import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct SharedLockInvalidationTests {
    @MainActor
    private func lockedPair(
        _ fixture: SharedStoreFixture,
        notifier: InProcessCrossProcessNotifier
    ) async throws -> (peer: VaultStore, waiting: VaultStore, gate: OneShotGate) {
        let peer = fixture.makeStore(engine: MockVaultEngine(), notifier: notifier)
        try await fixture.signIn(peer)
        try await peer.lock()

        let engine = MockVaultEngine()
        engine.currentStatus = .locked
        let gate = OneShotGate()
        engine.unlockGate = gate
        engine.userKeyGate = gate
        let waiting = fixture.makeStore(engine: engine, notifier: notifier)
        return (peer, waiting, gate)
    }

    @Test
    @MainActor
    func peerLockDiscardsPendingPasswordUnlock() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await lockedPair(fixture, notifier: notifier)

        let unlock = Task { @MainActor in
            try await pair.waiting.unlockWithPassword("MasterPassword!2026")
        }
        try await pair.gate.waitUntilEntered()
        try await pair.peer.lock()
        await pair.waiting.settleCrossProcessSignals()
        pair.gate.open()
        try? await unlock.value

        #expect(pair.waiting.status != .unlocked)
        #expect(pair.waiting.items.isEmpty)
    }

    @Test
    @MainActor
    func peerLockDiscardsPendingBiometricUnlock() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let pair = try await lockedPair(fixture, notifier: notifier)

        let unlock = Task { @MainActor in
            try await pair.waiting.unlockWithBiometrics()
        }
        try await pair.gate.waitUntilEntered()
        try await pair.peer.lock()
        await pair.waiting.settleCrossProcessSignals()
        pair.gate.open()
        try? await unlock.value

        #expect(pair.waiting.status != .unlocked)
        #expect(pair.waiting.items.isEmpty)
        #expect(notifier.postedCount(.lock) == 2)
    }

    @Test
    @MainActor
    func ownLockSignalDoesNotInvalidateAnUnlockStartedRightAfter() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let engine = MockVaultEngine()
        let gate = OneShotGate()
        engine.unlockGate = gate
        let store = fixture.makeStore(engine: engine, notifier: notifier)
        try await fixture.signIn(store)

        notifier.holdDeliveries()
        try await store.lock()
        let unlock = Task { @MainActor in
            try await store.unlockWithPassword("MasterPassword!2026")
        }
        try await gate.waitUntilEntered()
        notifier.releaseHeldDeliveries()
        await store.settleCrossProcessSignals()
        gate.open()
        try await unlock.value

        #expect(store.status == .unlocked)
    }

    @Test
    @MainActor
    func foreignOriginLockLocksAnUnlockedReceiverEvenAfterItLockedItselfEarlier() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let store = fixture.makeStore(engine: MockVaultEngine(), notifier: notifier)
        try await fixture.signIn(store)
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        await store.settleCrossProcessSignals()
        #expect(store.status == .unlocked)

        notifier.post(.lock, origin: 42)
        await store.settleCrossProcessSignals()

        #expect(store.status == .locked)
    }

    @Test
    @MainActor
    func unknownOriginIsTreatedAsAPeerSignal() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        notifier.deliversUnknownOrigin = true
        let engine = MockVaultEngine()
        let gate = OneShotGate()
        engine.unlockGate = gate
        let store = fixture.makeStore(engine: engine, notifier: notifier)
        try await fixture.signIn(store)
        try await store.lock()
        await store.settleCrossProcessSignals()

        let unlock = Task { @MainActor in
            try await store.unlockWithPassword("MasterPassword!2026")
        }
        try await gate.waitUntilEntered()
        notifier.post(.lock, origin: 42)
        await store.settleCrossProcessSignals()
        gate.open()
        try await unlock.value

        #expect(store.status != .unlocked)
    }

    @Test
    @MainActor
    func foreignOriginSignOutIsAppliedByAnUnlockedReceiver() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let receiver = fixture.makeStore(engine: MockVaultEngine(), notifier: notifier)
        let peer = fixture.makeStore(engine: MockVaultEngine(), notifier: notifier)
        try await fixture.signIn(receiver)
        try await receiver.lock()
        try await receiver.unlockWithPassword("MasterPassword!2026")
        await receiver.settleCrossProcessSignals()

        try await peer.signOut()
        await receiver.settleCrossProcessSignals()

        #expect(receiver.status == .signedOut)
    }

    @Test
    @MainActor
    func lateDiscardedBiometricUnlockDoesNotLockAnEngineANewerUnlockOpened() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let peer = fixture.makeStore(engine: MockVaultEngine(), notifier: notifier)
        try await fixture.signIn(peer)
        try await peer.lock()

        let engine = MockVaultEngine()
        engine.currentStatus = .locked
        let gate = OneShotGate()
        engine.userKeyGate = gate
        let waiting = fixture.makeStore(engine: engine, notifier: notifier)

        let biometric = Task { @MainActor in
            try await waiting.unlockWithBiometrics()
        }
        try await gate.waitUntilEntered()
        try await peer.lock()
        await waiting.settleCrossProcessSignals()
        try await waiting.unlockWithPassword("MasterPassword!2026")
        #expect(waiting.status == .unlocked)
        let locksBefore = engine.lockCallCount

        gate.open()
        try? await biometric.value

        #expect(waiting.status == .unlocked)
        #expect(engine.lockCallCount == locksBefore)
    }
}
