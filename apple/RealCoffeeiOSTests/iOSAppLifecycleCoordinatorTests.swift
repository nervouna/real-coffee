import Foundation
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffeeiOS

private final class MutableClock: @unchecked Sendable {
    var now: Date

    init(now: Date = Date(timeIntervalSince1970: 1_765_000_000)) {
        self.now = now
    }
}

@Suite
struct iOSAppLifecycleCoordinatorTests {
    @Test
    @MainActor
    func backgroundLocksImmediatelyWhenConfigured() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [iOSTestFixtures.login(id: "1", name: "GitHub")]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(harness.store.status == .unlocked)

        let clock = MutableClock()
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            dateProvider: { clock.now }
        )
        coordinator.setLockTimeout(.immediately)

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)

        #expect(harness.store.status == .locked)
        #expect(harness.store.items.isEmpty)
        #expect(!auth.hasAttemptedAutoBiometricUnlock)
    }

    @Test
    @MainActor
    func backgroundTimeoutLocksOnlyAfterConfiguredIntervalElapses() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let clock = MutableClock()
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            dateProvider: { clock.now }
        )
        coordinator.setLockTimeout(.oneMinute)

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        #expect(harness.store.status == .unlocked)

        clock.now = clock.now.addingTimeInterval(30)
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        #expect(harness.store.status == .unlocked)

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        clock.now = clock.now.addingTimeInterval(65)
        harness.biometrics.nextResult = .failure(.cancelled)
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)

        #expect(harness.store.status == .locked)
        #expect(auth.biometricUnlockAttemptCount == 1)
    }

    @Test
    @MainActor
    func neverLockTimeoutKeepsVaultUnlockedAcrossBackground() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let clock = MutableClock()
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            dateProvider: { clock.now }
        )
        coordinator.setLockTimeout(.never)

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        clock.now = clock.now.addingTimeInterval(86_400)
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)

        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func inactiveTransitionsDoNotSpamAutoFaceIdWhileForegroundResumeRetriesOnce() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        let clock = MutableClock()
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            dateProvider: { clock.now }
        )
        harness.biometrics.nextResult = .failure(.cancelled)

        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(harness.store.status == .locked)

        await coordinator.handleScenePhaseChange(.inactive, authViewModel: auth)
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 1)

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        harness.biometrics.nextResult = .success(())
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 2)
        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func activePhaseRecordsUserActivityAndResetsIdleTimer() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.store.idleAutoLockTimeoutSeconds = 0.08

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )
        let auth = AuthViewModel()

        try await Task.sleep(for: .milliseconds(45))
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        try await Task.sleep(for: .milliseconds(55))
        #expect(harness.store.status == .unlocked)

        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.store.status == .locked)
    }

    @Test
    func hostBundleEmitsRCAppIdentifierPrefixInfoPlistKey() {
        #expect((Bundle.main.infoDictionary?["RCAppIdentifierPrefix"] as? String) != nil)
    }
}
