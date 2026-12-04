import AppKit
import Foundation
import RealCoffeeKit

private final class NotificationObserverBag: @unchecked Sendable {
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        tokens.append(token)
    }

    deinit {
        for token in tokens {
            center.removeObserver(token)
        }
    }
}

@MainActor
final class AppLifecycleCoordinator {
    private weak var store: VaultStore?
    private let workspaceNotificationCenter: NotificationCenter
    private let observerBag: NotificationObserverBag

    init(
        store: VaultStore,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.store = store
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.observerBag = NotificationObserverBag(center: workspaceNotificationCenter)
        registerNotifications()
    }

    func recordUserActivity() {
        store?.recordUserActivity()
    }

    func handleLockTrigger() {
        guard let store, store.status == .unlocked else {
            return
        }
        Task { @MainActor [weak store] in
            guard let store, store.status == .unlocked else {
                return
            }
            try? await store.lock()
        }
    }

    private func registerNotifications() {
        let names: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in names {
            let token = workspaceNotificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleLockTrigger()
                }
            }
            observerBag.add(token)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var lifecycleCoordinator: AppLifecycleCoordinator?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
