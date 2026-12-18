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
protocol UserInputMonitoring: AnyObject {
    func start(onInput: @escaping @MainActor () -> Void)
    func stop()
}

private final class EventMonitorToken: @unchecked Sendable {
    private let token: Any

    init(token: Any) {
        self.token = token
    }

    deinit {
        NSEvent.removeMonitor(token)
    }
}

@MainActor
final class LocalEventUserInputMonitor: UserInputMonitoring {
    private var token: EventMonitorToken?

    func start(onInput: @escaping @MainActor () -> Void) {
        stop()
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved,
        ]
        let registered = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                onInput()
            }
            return event
        }
        token = registered.map { EventMonitorToken(token: $0) }
    }

    func stop() {
        token = nil
    }
}

@MainActor
final class AppLifecycleCoordinator {
    static let minimumActivityInterval: TimeInterval = 1

    private(set) weak var store: VaultStore?
    private weak var authViewModel: AuthViewModel?
    private let workspaceNotificationCenter: NotificationCenter
    private let observerBag: NotificationObserverBag
    private let applicationObserverBag: NotificationObserverBag
    private let inputMonitor: any UserInputMonitoring
    private let dateProvider: () -> Date
    private let isApplicationActive: () -> Bool
    private var lastForwardedActivity: Date?

    init(
        store: VaultStore,
        authViewModel: AuthViewModel? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        applicationNotificationCenter: NotificationCenter = .default,
        inputMonitor: any UserInputMonitoring = LocalEventUserInputMonitor(),
        dateProvider: @escaping () -> Date = { .now },
        isApplicationActive: @escaping () -> Bool = { NSApp.isActive }
    ) {
        self.store = store
        self.authViewModel = authViewModel
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.observerBag = NotificationObserverBag(center: workspaceNotificationCenter)
        self.applicationObserverBag = NotificationObserverBag(center: applicationNotificationCenter)
        self.inputMonitor = inputMonitor
        self.dateProvider = dateProvider
        self.isApplicationActive = isApplicationActive
        registerNotifications()
        applicationObserverBag.add(
            applicationNotificationCenter.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.store?.refreshCredentialIdentities()
                    self?.store?.appDidBecomeActive()
                    await self?.startAutomaticBiometricUnlock()
                }
            }
        )
        applicationObserverBag.add(
            applicationNotificationCenter.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.authViewModel?.applicationDidResignActive()
                }
            }
        )
        applicationObserverBag.add(
            applicationNotificationCenter.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                nonisolated(unsafe) let window = notification.object as? NSWindow
                Task { @MainActor [weak self] in
                    if let window, Self.isMainWindow(window) {
                        await self?.startAutomaticBiometricUnlock()
                    }
                }
            }
        )
        inputMonitor.start { [weak self] in
            self?.handleUserInput()
        }
    }

    static func isMainWindow(_ window: NSWindow) -> Bool {
        window.canBecomeMain && !(window is NSPanel) && window.title == "Real Coffee"
    }

    func startAutomaticBiometricUnlock() async {
        guard let store, let authViewModel, isApplicationActive() else {
            return
        }
        await authViewModel.triggerAutoBiometricUnlockIfNeeded(store: store)
    }

    func recordUserActivity() {
        store?.recordUserActivity()
    }

    func handleUserInput() {
        let now = dateProvider()
        if let last = lastForwardedActivity,
           now.timeIntervalSince(last) < Self.minimumActivityInterval {
            return
        }
        lastForwardedActivity = now
        recordUserActivity()
    }

    func handleLockTrigger() {
        guard let store else {
            return
        }
        guard store.status == .unlocked else {
            store.noteLockTrigger()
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
        observerBag.add(
            workspaceNotificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.store?.appDidBecomeActive()
                }
            }
        )
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) static weak var running: AppDelegate?

    var lifecycleCoordinator: AppLifecycleCoordinator?

    override init() {
        super.init()
        Self.running = self
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
