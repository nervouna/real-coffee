import AppKit
import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct AppLifecycleCoordinatorTests {
    @Test
    @MainActor
    func sleepAndSessionResignNotificationsLockUnlockedVault() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "1", name: "GitHub"),
        ]

        let center = NotificationCenter()
        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: center
        )
        _ = coordinator

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(harness.store.status == .unlocked)

        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.store.status == .locked)
        #expect(harness.store.items.isEmpty)

        try await harness.store.unlockWithPassword("MasterPassword!2026")
        #expect(harness.store.status == .unlocked)

        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.store.status == .locked)
    }

    @Test
    @MainActor
    func sleepAndScreenTriggersCountAsLocksWhileLocked() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let center = NotificationCenter()
        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: center
        )
        _ = coordinator
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        for name in [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            let before = harness.store.lockArrivals
            center.post(name: name, object: nil)
            try await Task.sleep(for: .milliseconds(50))
            #expect(harness.store.lockArrivals != before)
            #expect(harness.store.status == .locked)
        }
    }

    @Test
    @MainActor
    func becomingActiveReportsActivationToAutomaticSyncOnce() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let center = NotificationCenter()
        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: NotificationCenter(),
            applicationNotificationCenter: center
        )
        _ = coordinator
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.automaticSyncEnabled = true
        let before = harness.engine.syncCallCount

        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(300))

        #expect(harness.engine.syncCallCount == before + 1)
    }

    @Test
    @MainActor
    func wakingReportsActivationToAutomaticSyncOnce() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let center = NotificationCenter()
        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: center,
            applicationNotificationCenter: NotificationCenter()
        )
        _ = coordinator
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.automaticSyncEnabled = true
        let before = harness.engine.syncCallCount

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(300))

        #expect(harness.engine.syncCallCount == before + 1)
    }

    @Test
    @MainActor
    func becomingActiveRefreshesCredentialIdentitiesOnlyWhileUnlocked() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "1", name: "GitHub"),
        ]

        let center = NotificationCenter()
        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: NotificationCenter(),
            applicationNotificationCenter: center
        )
        _ = coordinator

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let writesAfterSignIn = await harness.credentialIdentityStore.replacedIdentityCounts.count

        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(100))
        let writesAfterActive = await harness.credentialIdentityStore.replacedIdentityCounts.count
        #expect(writesAfterActive == writesAfterSignIn + 1)

        try await harness.store.lock()
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(100))
        let writesWhileLocked = await harness.credentialIdentityStore.replacedIdentityCounts.count
        #expect(writesWhileLocked == writesAfterActive)
    }

    @Test
    @MainActor
    func idleTimeoutLocksAndUserActivityResetsTimer() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.store.idleAutoLockTimeoutSeconds = 0.08

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: NotificationCenter()
        )
        try await Task.sleep(for: .milliseconds(45))
        coordinator.recordUserActivity()
        try await Task.sleep(for: .milliseconds(55))
        #expect(harness.store.status == .unlocked)

        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.store.status == .locked)
    }
}

@MainActor
private final class FakeUserInputMonitor: UserInputMonitoring {
    private var handler: (@MainActor () -> Void)?

    func start(onInput: @escaping @MainActor () -> Void) {
        handler = onInput
    }

    func stop() {
        handler = nil
    }

    func send() {
        handler?()
    }
}

@MainActor
private final class MutableClock {
    var now = Date(timeIntervalSince1970: 1_000)
}

@Suite
struct UserInputIdleTimerTests {
    @Test
    func unsignedTestBuildEnablesStorageFallbackThroughInfoPlist() {
        #expect(Bundle.main.infoDictionary?["RCAllowStorageFallback"] as? String == "YES")
        #expect(StorageFallbackPolicy.bundleDefault == .allowed)
    }

    @Test
    @MainActor
    func userInputResetsTheIdleTimerAndIsThrottled() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let monitor = FakeUserInputMonitor()
        let clock = MutableClock()
        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: NotificationCenter(),
            inputMonitor: monitor,
            dateProvider: { clock.now }
        )
        _ = coordinator

        let baseline = harness.store.idleTimerResetCount
        monitor.send()
        #expect(harness.store.idleTimerResetCount == baseline + 1)

        monitor.send()
        monitor.send()
        #expect(harness.store.idleTimerResetCount == baseline + 1)

        clock.now = clock.now.addingTimeInterval(AppLifecycleCoordinator.minimumActivityInterval + 0.5)
        monitor.send()
        #expect(harness.store.idleTimerResetCount == baseline + 2)
    }

    @Test
    @MainActor
    func userInputDoesNotScheduleATimerWhileLocked() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        let monitor = FakeUserInputMonitor()
        let coordinator = AppLifecycleCoordinator(
            store: harness.store,
            workspaceNotificationCenter: NotificationCenter(),
            inputMonitor: monitor
        )
        _ = coordinator

        let baseline = harness.store.idleTimerResetCount
        monitor.send()
        #expect(harness.store.idleTimerResetCount == baseline)
    }
}
