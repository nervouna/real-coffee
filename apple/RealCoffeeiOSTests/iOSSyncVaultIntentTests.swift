import Foundation
import RealCoffeeKit
import Security
import Testing
@testable import RealCoffeeiOS

@MainActor
private final class FakeRefreshingStore: VaultRefreshing {
    let status: VaultStatus
    let result: Result<Bool, any Error>
    private(set) var refreshCount = 0

    init(status: VaultStatus = .unlocked, result: Result<Bool, any Error>) {
        self.status = status
        self.result = result
    }

    func refreshIfChanged() async throws -> Bool {
        refreshCount += 1
        return try result.get()
    }
}

private func text(_ resource: LocalizedStringResource) -> String {
    String(localized: resource)
}

@Suite
struct iOSSyncVaultIntentTests {
    @Test
    @MainActor
    func aChangeFreeRunReportsUpToDate() async throws {
        let store = FakeRefreshingStore(result: .success(false))

        let outcome = try await SyncVaultRunner.run(store)

        #expect(outcome == .upToDate)
        #expect(text(outcome.message) == "Your vault is already up to date.")
        #expect(store.refreshCount == 1)
    }

    @Test
    @MainActor
    func aRunThatFetchedChangesReportsSynced() async throws {
        let store = FakeRefreshingStore(result: .success(true))

        let outcome = try await SyncVaultRunner.run(store)

        #expect(outcome == .synced)
        #expect(text(outcome.message) == "Your vault is synced.")
    }

    @Test(arguments: [
        (FfiError.SignedOut as any Error, SyncVaultFailure.signedOut),
        (VaultStoreError.notSignedIn as any Error, SyncVaultFailure.signedOut),
        (KeychainStoreError.interactionNotAllowed as any Error, SyncVaultFailure.deviceLocked),
        (KeychainStoreError.osStatus(errSecInteractionNotAllowed) as any Error, SyncVaultFailure.deviceLocked),
        (FfiError.Network(message: "https://vault.example down") as any Error, SyncVaultFailure.unreachable),
        (VaultStoreError.syncAlreadyInProgress as any Error, SyncVaultFailure.busy),
        (FfiError.Storage(message: "disk") as any Error, SyncVaultFailure.failed),
        (KeychainStoreError.decodingFailed as any Error, SyncVaultFailure.failed),
    ])
    @MainActor
    func eachFailureMapsToItsReadableError(error: any Error, expected: SyncVaultFailure) async {
        let store = FakeRefreshingStore(result: .failure(error))

        do {
            _ = try await SyncVaultRunner.run(store)
            Issue.record("expected a failure")
        } catch let failure as SyncVaultFailure {
            #expect(failure == expected)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test
    func theErrorMessagesAreReadableAndCarryNoVaultContent() {
        let messages = [
            SyncVaultFailure.signedOut,
            .deviceLocked,
            .unreachable,
            .busy,
            .failed,
        ].map { text($0.localizedStringResource) }

        #expect(Set(messages).count == messages.count)
        #expect(messages.allSatisfy { !$0.contains("vault.example") && !$0.contains("disk") })
    }

    @Test
    @MainActor
    func aLockedStoreStaysLockedAndIsRefreshedExactlyOnce() async throws {
        let store = FakeRefreshingStore(status: .locked, result: .success(true))

        let outcome = try await SyncVaultRunner.run(store)

        #expect(outcome == .synced)
        #expect(store.refreshCount == 1)
        #expect(store.status == .locked)
    }

    @Test
    @MainActor
    func aRealLockedStoreSyncsWithoutUnlockingOrAuthenticating() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        let authenticatedBefore = harness.keychainBackend.authenticatedReadReasons.count
        let biometricBefore = harness.keychainBackend.biometryOnlyReadReasons.count
        let gateBefore = harness.biometrics.callCount
        let unlocksBefore = harness.engine.unlockWithUserKeyCallCount
        let syncsBefore = harness.engine.syncCallCount

        let outcome = try await SyncVaultRunner.run(harness.store)

        #expect(outcome == .synced)
        #expect(harness.engine.syncCallCount == syncsBefore + 1)
        #expect(harness.store.status == .locked)
        #expect(harness.keychainBackend.authenticatedReadReasons.count == authenticatedBefore)
        #expect(harness.keychainBackend.biometryOnlyReadReasons.count == biometricBefore)
        #expect(harness.engine.unlockWithUserKeyCallCount == unlocksBefore)
        #expect(harness.biometrics.callCount == gateBefore)
    }
}
