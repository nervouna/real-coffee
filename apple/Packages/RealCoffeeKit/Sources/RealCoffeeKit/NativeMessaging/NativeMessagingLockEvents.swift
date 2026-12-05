import Foundation
#if os(macOS)
import AppKit
#endif

public enum NativeMessagingLockEvent: Sendable, Equatable, CaseIterable {
    case screenLocked
    case willSleep
    case sessionResignedActive
}

@MainActor
public protocol NativeMessagingLockEventSource: AnyObject, Sendable {
    func start(_ handler: @escaping @MainActor @Sendable (NativeMessagingLockEvent) -> Void)
    func stop()
}

#if os(macOS)
@MainActor
public final class SystemLockEventSource: NativeMessagingLockEventSource {
    public static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")

    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private var observations: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    public init(workspaceCenter: NotificationCenter? = nil, distributedCenter: NotificationCenter? = nil) {
        self.workspaceCenter = workspaceCenter ?? NSWorkspace.shared.notificationCenter
        self.distributedCenter = distributedCenter ?? DistributedNotificationCenter.default()
    }

    public func start(_ handler: @escaping @MainActor @Sendable (NativeMessagingLockEvent) -> Void) {
        stop()
        let subscriptions: [(NotificationCenter, Notification.Name, NativeMessagingLockEvent)] = [
            (distributedCenter, Self.screenLockedNotification, .screenLocked),
            (workspaceCenter, NSWorkspace.willSleepNotification, .willSleep),
            (workspaceCenter, NSWorkspace.sessionDidResignActiveNotification, .sessionResignedActive),
        ]
        observations = subscriptions.map { center, name, event in
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    handler(event)
                }
            }
            return (center, token)
        }
    }

    public func stop() {
        for observation in observations {
            observation.center.removeObserver(observation.token)
        }
        observations = []
    }
}
#endif
