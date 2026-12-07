import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

private final class MainCapableWindow: NSWindow {
    override var canBecomeMain: Bool { true }
}

@Suite
struct AutomaticBiometricUnlockTests {
    @MainActor
    private static func signedInHarness() async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = [
            TestFixtures.login(id: "1", name: "GitHub"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.biometrics.nextResult = .failure(.cancelled)
        return harness
    }

    @MainActor
    private static func settle() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

    @MainActor
    private static func window(titled title: String) -> NSWindow {
        let window = MainCapableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.title = title
        return window
    }

    @MainActor
    private static func coordinator(
        store: VaultStore,
        auth: AuthViewModel,
        applicationCenter: NotificationCenter
    ) -> AppLifecycleCoordinator {
        AppLifecycleCoordinator(
            store: store,
            authViewModel: auth,
            workspaceNotificationCenter: NotificationCenter(),
            applicationNotificationCenter: applicationCenter
        )
    }

    @Test
    @MainActor
    func lockingWhileActiveStartsNoAttempt() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let auth = AuthViewModel()
        let coordinator = Self.coordinator(
            store: harness.store,
            auth: auth,
            applicationCenter: NotificationCenter()
        )
        _ = coordinator

        try await harness.store.lock()
        let host = Self.window(titled: "Lock Host")
        host.setContentSize(NSSize(width: 600, height: 400))
        host.contentView = NSHostingView(
            rootView: LockView(store: harness.store, authViewModel: auth)
        )
        host.orderFrontRegardless()
        defer { host.close() }
        try await Self.settle()

        #expect(harness.store.status == .locked)
        #expect(harness.biometrics.callCount == 0)
        #expect(auth.biometricUnlockAttemptCount == 0)
    }

    @Test
    @MainActor
    func activationAfterLockStartsExactlyOneAttempt() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let auth = AuthViewModel()
        let applicationCenter = NotificationCenter()
        let coordinator = Self.coordinator(
            store: harness.store,
            auth: auth,
            applicationCenter: applicationCenter
        )
        _ = coordinator

        try await harness.store.lock()
        try await Self.settle()
        #expect(harness.biometrics.callCount == 0)

        applicationCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Self.settle()
        #expect(harness.biometrics.callCount == 1)
        #expect(auth.biometricUnlockAttemptCount == 1)
    }

    @Test
    @MainActor
    func cancelledAttemptIsNotRetriedWithinTheSameActivation() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let auth = AuthViewModel()
        let applicationCenter = NotificationCenter()
        let coordinator = Self.coordinator(
            store: harness.store,
            auth: auth,
            applicationCenter: applicationCenter
        )
        _ = coordinator
        let main = Self.window(titled: "Real Coffee")

        try await harness.store.lock()
        applicationCenter.post(name: NSWindow.didBecomeKeyNotification, object: main)
        try await Self.settle()
        #expect(harness.biometrics.callCount == 1)
        applicationCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Self.settle()
        applicationCenter.post(name: NSWindow.didBecomeKeyNotification, object: main)
        try await Self.settle()
        #expect(harness.biometrics.callCount == 1)

        applicationCenter.post(name: NSApplication.didResignActiveNotification, object: nil)
        try await Self.settle()
        applicationCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        applicationCenter.post(name: NSWindow.didBecomeKeyNotification, object: main)
        try await Self.settle()
        #expect(harness.biometrics.callCount == 2)
    }

    @Test
    @MainActor
    func onlyTheMainWindowBecomingKeyStartsAnAttempt() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let auth = AuthViewModel()
        let applicationCenter = NotificationCenter()
        let coordinator = Self.coordinator(
            store: harness.store,
            auth: auth,
            applicationCenter: applicationCenter
        )
        _ = coordinator

        try await harness.store.lock()
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        panel.title = "Real Coffee"
        applicationCenter.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        let settings = Self.window(titled: "Settings")
        applicationCenter.post(name: NSWindow.didBecomeKeyNotification, object: settings)
        try await Self.settle()
        #expect(harness.biometrics.callCount == 0)

        let main = Self.window(titled: "Real Coffee")
        applicationCenter.post(name: NSWindow.didBecomeKeyNotification, object: main)
        try await Self.settle()
        #expect(harness.biometrics.callCount == 1)
    }

    @Test
    @MainActor
    func touchIDButtonPathUnlocksAfterACancelledAutomaticAttempt() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let auth = AuthViewModel()
        try await harness.store.lock()

        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)
        #expect(harness.store.status == .locked)

        harness.biometrics.nextResult = .success(())
        await auth.unlockWithBiometrics(store: harness.store)
        #expect(harness.store.status == .unlocked)
        #expect(harness.biometrics.callCount == 2)
    }
}
