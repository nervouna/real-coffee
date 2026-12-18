import Foundation
import RealCoffeeKit
import Security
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
    func becomingActiveReportsActivationToAutomaticSyncOnce() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.automaticSyncEnabled = true
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )
        let before = harness.engine.syncCallCount

        await coordinator.handleScenePhaseChange(.active, authViewModel: AuthViewModel())
        try await Task.sleep(for: .milliseconds(300))

        #expect(harness.engine.syncCallCount == before + 1)
    }

    @Test
    @MainActor
    func inactiveAndBackgroundDoNotReportActivationToAutomaticSync() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.automaticSyncEnabled = true
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )
        coordinator.setLockTimeout(.never)
        let before = harness.engine.syncCallCount

        await coordinator.handleScenePhaseChange(.inactive, authViewModel: AuthViewModel())
        await coordinator.handleScenePhaseChange(.background, authViewModel: AuthViewModel())
        try await Task.sleep(for: .milliseconds(300))

        #expect(harness.engine.syncCallCount == before)
    }

    @Test
    @MainActor
    func becomingActiveWhileLockedRefreshesOnceAndLeavesTheVaultLocked() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        harness.store.automaticSyncEnabled = true
        harness.biometrics.nextResult = .failure(.cancelled)
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )
        let before = harness.engine.syncCallCount

        await coordinator.handleScenePhaseChange(.active, authViewModel: AuthViewModel())
        let deadline = ContinuousClock.now + .seconds(60)
        while harness.engine.syncCallCount == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(harness.store.status == .locked)
        #expect(harness.engine.syncCallCount == before + 1)
    }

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
    @MainActor
    func automaticFaceIdWaitsUntilTheSceneIsActiveAfterABackgroundLock() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )
        coordinator.setLockTimeout(.immediately)

        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        await coordinator.handleScenePhaseChange(.inactive, authViewModel: auth)
        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        #expect(harness.store.status == .locked)

        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        await coordinator.handleScenePhaseChange(.inactive, authViewModel: auth)
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 0)
        #expect(harness.keychainBackend.authenticatedReadReasons.isEmpty)
        #expect(!auth.hasAttemptedAutoBiometricUnlock)

        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func automaticFaceIdIsNotStartedBeforeTheSceneFirstBecomesActive() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )

        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 0)

        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func lockWhileTheSceneIsActivePromptsAutomaticFaceIdAtOnce() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)

        try await harness.store.lock()
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func interactionNotAllowedWhileTheSceneLeavesActiveRetriesOnTheNextActivation() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults
        )
        coordinator.setLockTimeout(.immediately)
        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        #expect(harness.store.status == .locked)

        let gate = BiometricGate()
        harness.keychainBackend.authenticationGate = {
            gate.pass()
            throw KeychainStoreError.osStatus(errSecInteractionNotAllowed)
        }
        let resume = Task { @MainActor in
            await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        }
        try await gate.waitUntilEntered()
        await coordinator.handleScenePhaseChange(.inactive, authViewModel: auth)
        gate.open()
        await resume.value

        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(auth.errorMessage == nil)
        #expect(!auth.hasAttemptedAutoBiometricUnlock)
        #expect(harness.store.status == .locked)

        harness.biometrics.attach(to: harness.keychainBackend)
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 2)
        #expect(auth.errorMessage == nil)
        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func coldLaunchWhoseBootstrapFinishesBeforeTheSceneBecomesActivePromptsOnceOnActivation() async throws {
        let launch = try await LockedVaultLaunch.make()
        defer { launch.cleanup() }
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: launch.store,
            userDefaults: launch.harness.userDefaults
        )

        await coordinator.handleInitialScenePhase(.inactive, authViewModel: auth)
        try await launch.store.bootstrap()
        #expect(launch.store.status == .locked)
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 0)

        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(launch.store.status == .unlocked)
    }

    @Test
    @MainActor
    func coldLaunchWhoseSceneBecomesActiveBeforeBootstrapFinishesPromptsOnceAfterBootstrap() async throws {
        let launch = try await LockedVaultLaunch.make()
        defer { launch.cleanup() }
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: launch.store,
            userDefaults: launch.harness.userDefaults
        )

        await coordinator.handleInitialScenePhase(.inactive, authViewModel: auth)
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 0)

        try await launch.store.bootstrap()
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(launch.store.status == .unlocked)
    }

    @Test
    @MainActor
    func coldLaunchIntoAnAlreadyActiveScenePromptsOnceWithoutAnyPhaseChange() async throws {
        let launch = try await LockedVaultLaunch.make()
        defer { launch.cleanup() }
        let cover = RecordingPrivacyCover()
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: launch.store,
            userDefaults: launch.harness.userDefaults,
            privacyCover: cover
        )

        await coordinator.handleInitialScenePhase(.active, authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 0)

        try await launch.store.bootstrap()
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(launch.store.status == .unlocked)
        #expect(cover.showCount == 0)
        #expect(!coordinator.isPrivacyCoverVisible)
        #expect(coordinator.backgroundedAt == nil)
    }

    @Test
    @MainActor
    func activeInitialPhaseDeliveredAfterBootstrapPromptsOnce() async throws {
        let launch = try await LockedVaultLaunch.make()
        defer { launch.cleanup() }
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: launch.store,
            userDefaults: launch.harness.userDefaults
        )

        try await launch.store.bootstrap()
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)
        #expect(auth.biometricUnlockAttemptCount == 0)

        await coordinator.handleInitialScenePhase(.active, authViewModel: auth)
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(launch.store.status == .unlocked)
    }

    @Test
    @MainActor
    func initialPhaseArrivingAfterAPhaseChangeIsIgnored() async throws {
        let launch = try await LockedVaultLaunch.make()
        defer { launch.cleanup() }
        let auth = AuthViewModel()
        let coordinator = iOSAppLifecycleCoordinator(
            store: launch.store,
            userDefaults: launch.harness.userDefaults
        )
        try await launch.store.bootstrap()

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        await coordinator.handleInitialScenePhase(.active, authViewModel: auth)
        await coordinator.triggerAutoBiometricUnlockIfActive(authViewModel: auth)

        #expect(auth.biometricUnlockAttemptCount == 0)
        #expect(!coordinator.isSceneActive)
        #expect(launch.store.status == .locked)
    }

    @Test
    func hostBundleEmitsRCAppIdentifierPrefixInfoPlistKey() {
        #expect((Bundle.main.infoDictionary?["RCAppIdentifierPrefix"] as? String) != nil)
    }

    @Test
    func unsignedTestBuildEnablesStorageFallbackThroughInfoPlist() {
        #expect(Bundle.main.infoDictionary?["RCAllowStorageFallback"] as? String == "YES")
        #expect(StorageFallbackPolicy.bundleDefault == .allowed)
    }
}

private struct LockedVaultLaunch {
    let previousRun: iOSTestStoreHarness
    let harness: iOSTestStoreHarness

    var store: VaultStore { harness.store }

    @MainActor
    static func make() async throws -> LockedVaultLaunch {
        let previousRun = iOSTestStoreHarness.make()
        _ = try await previousRun.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await previousRun.store.lock()
        let harness = iOSTestStoreHarness.make(
            engine: previousRun.engine,
            keychainBackend: previousRun.keychainBackend,
            biometrics: previousRun.biometrics,
            defaultsSuiteName: previousRun.defaultsSuiteName
        )
        return LockedVaultLaunch(previousRun: previousRun, harness: harness)
    }

    @MainActor
    func cleanup() {
        harness.cleanup()
        previousRun.cleanup()
    }
}

@MainActor
private final class RecordingPrivacyCover: PrivacyCovering {
    private(set) var isShown = false
    private(set) var showCount = 0
    private(set) var hideCount = 0

    func show() {
        isShown = true
        showCount += 1
    }

    func hide() {
        isShown = false
        hideCount += 1
    }
}

@Suite
struct iOSPrivacyCoverTests {
    @Test
    @MainActor
    func inactiveAndBackgroundCoverContentAndActiveUnlockedVaultUncoversIt() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let cover = RecordingPrivacyCover()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            privacyCover: cover
        )
        coordinator.setLockTimeout(.never)
        let auth = AuthViewModel()
        #expect(!coordinator.isPrivacyCoverVisible)

        await coordinator.handleScenePhaseChange(.inactive, authViewModel: auth)
        #expect(coordinator.isPrivacyCoverVisible)
        #expect(cover.isShown)

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        #expect(coordinator.isPrivacyCoverVisible)
        #expect(cover.isShown)
        #expect(harness.store.status == .unlocked)

        await coordinator.handleScenePhaseChange(.inactive, authViewModel: auth)
        #expect(coordinator.isPrivacyCoverVisible)

        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        #expect(!coordinator.isPrivacyCoverVisible)
        #expect(!cover.isShown)
    }

    @Test
    @MainActor
    func coverStaysUpWhileTheLockedVaultIsBeingUnlockedAfterReturningActive() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let cover = RecordingPrivacyCover()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            privacyCover: cover
        )
        coordinator.setLockTimeout(.immediately)
        let auth = AuthViewModel()

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        #expect(harness.store.status == .locked)
        #expect(cover.isShown)

        let gate = BiometricGate()
        harness.keychainBackend.authenticationGate = { gate.pass() }
        let resume = Task { @MainActor in
            await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        }
        try await gate.waitUntilEntered()
        #expect(coordinator.isPrivacyCoverVisible)
        #expect(cover.isShown)
        #expect(harness.store.status == .locked)

        gate.open()
        await resume.value

        #expect(harness.store.status == .unlocked)
        #expect(!coordinator.isPrivacyCoverVisible)
        #expect(!cover.isShown)
    }

    @Test
    @MainActor
    func coverIsRemovedAfterFailedBiometricsSoTheLockScreenIsReachable() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let cover = RecordingPrivacyCover()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            privacyCover: cover
        )
        coordinator.setLockTimeout(.immediately)
        let auth = AuthViewModel()

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        harness.biometrics.nextResult = .failure(.cancelled)
        await coordinator.handleScenePhaseChange(.active, authViewModel: auth)

        #expect(harness.store.status == .locked)
        #expect(!coordinator.isPrivacyCoverVisible)
        #expect(!cover.isShown)
    }

    @Test
    @MainActor
    func staleActiveHandlerCannotUncoverAfterTheSceneLeftActiveAgain() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let cover = RecordingPrivacyCover()
        let coordinator = iOSAppLifecycleCoordinator(
            store: harness.store,
            userDefaults: harness.userDefaults,
            privacyCover: cover
        )
        coordinator.setLockTimeout(.immediately)
        let auth = AuthViewModel()

        await coordinator.handleScenePhaseChange(.background, authViewModel: auth)
        let gate = BiometricGate()
        harness.keychainBackend.authenticationGate = { gate.pass() }
        let resume = Task { @MainActor in
            await coordinator.handleScenePhaseChange(.active, authViewModel: auth)
        }
        try await gate.waitUntilEntered()
        await coordinator.handleScenePhaseChange(.inactive, authViewModel: auth)
        gate.open()
        await resume.value

        #expect(coordinator.isPrivacyCoverVisible)
        #expect(cover.isShown)
    }
}

private final class BiometricGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var entered = 0

    func pass() {
        condition.lock()
        defer { condition.unlock() }
        entered += 1
        condition.broadcast()
        while !isOpen {
            condition.wait()
        }
    }

    func open() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }

    func waitUntilEntered() async throws {
        for _ in 0..<2000 {
            if condition.withLock({ entered }) > 0 {
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw POSIXError(.ETIMEDOUT)
    }
}
