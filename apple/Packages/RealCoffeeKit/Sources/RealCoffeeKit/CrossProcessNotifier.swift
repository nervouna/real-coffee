import Foundation
import notify

public enum CrossProcessSignal: String, Sendable, CaseIterable {
    case lock
    case policyChanged
    case websiteIconsChanged
    case keyOffered

    public static let defaultNamespace = "io.damao.realcoffee"

    public static func namespace(
        for storageFallback: StorageFallbackPolicy,
        base: String = defaultNamespace
    ) -> String {
        storageFallback == .forbidden ? base : "\(base).unsigned"
    }

    public func notificationName(namespace: String = CrossProcessSignal.defaultNamespace) -> String {
        "\(namespace).\(rawValue)"
    }
}

public protocol CrossProcessObservation: AnyObject, Sendable {
    func cancel()
}

public protocol CrossProcessNotifying: Sendable {
    func post(_ signal: CrossProcessSignal, origin: UInt64)
    func observe(
        _ signal: CrossProcessSignal,
        handler: @escaping @Sendable (UInt64?) -> Void
    ) -> any CrossProcessObservation
}

private final class DarwinObservation: CrossProcessObservation, @unchecked Sendable {
    private let lock = NSLock()
    private var token: Int32?

    init(token: Int32) {
        self.token = token
    }

    func cancel() {
        let released = lock.withLock { () -> Int32? in
            let current = token
            token = nil
            return current
        }
        if let released {
            notify_cancel(released)
        }
    }

    deinit {
        cancel()
    }
}

public final class DarwinCrossProcessNotifier: CrossProcessNotifying, @unchecked Sendable {
    public let namespace: String
    private let lock = NSLock()
    private var postTokens: [String: Int32] = [:]

    public init(namespace: String) {
        self.namespace = namespace
    }

    deinit {
        for token in postTokens.values {
            notify_cancel(token)
        }
    }

    public func post(_ signal: CrossProcessSignal, origin: UInt64) {
        let name = signal.notificationName(namespace: namespace)
        if let token = postToken(for: name) {
            _ = notify_set_state(token, origin)
        }
        _ = notify_post(name)
    }

    public func observe(
        _ signal: CrossProcessSignal,
        handler: @escaping @Sendable (UInt64?) -> Void
    ) -> any CrossProcessObservation {
        let name = signal.notificationName(namespace: namespace)
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, DispatchQueue.main) { delivered in
            var state: UInt64 = 0
            let result = notify_get_state(delivered, &state)
            handler(result == NOTIFY_STATUS_OK && state != 0 ? state : nil)
        }
        return DarwinObservation(token: status == NOTIFY_STATUS_OK ? token : -1)
    }

    private func postToken(for name: String) -> Int32? {
        lock.withLock {
            if let existing = postTokens[name] {
                return existing
            }
            var token: Int32 = 0
            guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else {
                return nil
            }
            postTokens[name] = token
            return token
        }
    }
}
