import CoreFoundation
import Foundation

public enum CrossProcessSignal: String, Sendable, CaseIterable {
    case lock
    case policyChanged

    public static let defaultNamespace = "io.damao.realcoffee"

    public func notificationName(namespace: String = CrossProcessSignal.defaultNamespace) -> String {
        "\(namespace).\(rawValue)"
    }
}

public protocol CrossProcessObservation: AnyObject, Sendable {
    func cancel()
}

public protocol CrossProcessNotifying: Sendable {
    func post(_ signal: CrossProcessSignal)
    func observe(
        _ signal: CrossProcessSignal,
        handler: @escaping @Sendable () -> Void
    ) -> any CrossProcessObservation
}

private final class DarwinObservationBox: @unchecked Sendable {
    let handler: @Sendable () -> Void

    init(handler: @escaping @Sendable () -> Void) {
        self.handler = handler
    }
}

private final class DarwinObservation: CrossProcessObservation, @unchecked Sendable {
    private let lock = NSLock()
    private var box: Unmanaged<DarwinObservationBox>?
    private let name: String

    init(name: String, box: Unmanaged<DarwinObservationBox>) {
        self.name = name
        self.box = box
    }

    func cancel() {
        let released = lock.withLock { () -> Unmanaged<DarwinObservationBox>? in
            let current = box
            box = nil
            return current
        }
        guard let released else {
            return
        }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            released.toOpaque(),
            CFNotificationName(name as CFString),
            nil
        )
        released.release()
    }

    deinit {
        cancel()
    }
}

public struct DarwinCrossProcessNotifier: CrossProcessNotifying {
    public let namespace: String

    public init(namespace: String = CrossProcessSignal.defaultNamespace) {
        self.namespace = namespace
    }

    public func post(_ signal: CrossProcessSignal) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(signal.notificationName(namespace: namespace) as CFString),
            nil,
            nil,
            true
        )
    }

    public func observe(
        _ signal: CrossProcessSignal,
        handler: @escaping @Sendable () -> Void
    ) -> any CrossProcessObservation {
        let box = Unmanaged.passRetained(DarwinObservationBox(handler: handler))
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            box.toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else {
                    return
                }
                let handler = Unmanaged<DarwinObservationBox>.fromOpaque(observer)
                    .takeUnretainedValue()
                    .handler
                if Thread.isMainThread {
                    handler()
                } else {
                    DispatchQueue.main.async(execute: handler)
                }
            },
            signal.notificationName(namespace: namespace) as CFString,
            nil,
            .deliverImmediately
        )
        return DarwinObservation(name: signal.notificationName(namespace: namespace), box: box)
    }
}
