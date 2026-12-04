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
