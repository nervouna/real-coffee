#if os(macOS)
import Foundation

public enum KeyHandoffLocation {
    public static let socketName = "kh.sock"

    public static func socketPath(for environment: AppEnvironment) -> String? {
        guard case .appGroup = environment.storagePaths.source else {
            return nil
        }
        let path = environment.storagePaths.baseDirectory.appendingPathComponent(socketName, isDirectory: false).path
        guard (try? KeyHandoffSocket.address(for: path)) != nil else {
            return nil
        }
        return path
    }
}

private func onMainActor<T: Sendable>(_ body: @MainActor () throws -> T) rethrows -> T {
    if Thread.isMainThread {
        return try MainActor.assumeIsolated(body)
    }
    return try DispatchQueue.main.sync {
        try MainActor.assumeIsolated(body)
    }
}

public final class VaultKeyHandoffEndpoint: KeyHandoffEndpoint, @unchecked Sendable {
    private let store: VaultStore
    private let lock = NSLock()
    private var exchangeLockMark: UInt64?

    public init(store: VaultStore) {
        self.store = store
    }

    public func currentAccount() -> KeychainAccountMetadata? {
        let (account, mark) = onMainActor { [store] in
            (store.keyHandoffAccount, store.lockArrivals)
        }
        lock.withLock { exchangeLockMark = mark }
        return account
    }

    public func exportUserKey(for account: KeychainAccountMetadata) throws -> KeyHandoffSecret {
        try onMainActor { [store] in
            let key = try store.giveKey(for: account)
            store.noteKeyGiven()
            return key
        }
    }

    public func importUserKey(_ key: KeyHandoffSecret, for account: KeychainAccountMetadata) throws {
        let mark = lock.withLock { exchangeLockMark }
        guard let mark, let intake = onMainActor({ [store] in store.beginKeyIntake(for: account, lockMark: mark) }) else {
            throw KeyHandoffError.refused
        }
        let snapshot: UnlockedSnapshot?
        do {
            snapshot = try VaultStore.takeKey(key, into: intake)
        } catch {
            _ = onMainActor { [store] in store.completeKeyIntake(intake, snapshot: nil) }
            throw KeyHandoffError.refused
        }
        guard onMainActor({ [store] in store.completeKeyIntake(intake, snapshot: snapshot) }) else {
            throw KeyHandoffError.refused
        }
    }
}

private final class DeadlineRace<Value: Sendable>: @unchecked Sendable {
    private enum State {
        case waiting
        case claimed
        case done
    }

    private let lock = NSLock()
    private var state = State.waiting
    private var continuation: CheckedContinuation<Value?, Never>?

    func wait(_ start: @Sendable () -> Void) async -> Value? {
        await withCheckedContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            start()
        }
    }

    func claim() -> Bool {
        lock.withLock {
            guard state == .waiting else {
                return false
            }
            state = .claimed
            return true
        }
    }

    func finish(_ value: Value?) {
        resume(value, when: [.waiting, .claimed])
    }

    func expire() {
        resume(nil, when: [.waiting])
    }

    private func resume(_ value: Value?, when allowed: [State]) {
        let pending = lock.withLock { () -> CheckedContinuation<Value?, Never>? in
            guard allowed.contains(state) else {
                return nil
            }
            state = .done
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

private func onOwnThread(_ work: @escaping @Sendable () -> Void) {
    Thread(block: work).start()
}

private struct TakenKey: @unchecked Sendable {
    let snapshot: UnlockedSnapshot?
}

@MainActor
public final class KeyHandoffHostLink {
    public static let defaultDeadline: Duration = .seconds(1)

    private let store: VaultStore
    private let client: KeyHandoffClient
    private let deadline: Duration
    private var offers: [UInt64: Task<Void, Never>] = [:]
    private var nextOffer: UInt64 = 0

    public init(store: VaultStore, client: KeyHandoffClient, deadline: Duration = KeyHandoffHostLink.defaultDeadline) {
        self.store = store
        self.client = client
        self.deadline = deadline
    }

    public static func live(store: VaultStore) -> KeyHandoffHostLink? {
        guard let path = KeyHandoffLocation.socketPath(for: store.environment),
              let verifier = try? KeyHandoffPeerVerifier.forCurrentProcess()
        else {
            return nil
        }
        return KeyHandoffHostLink(store: store, client: KeyHandoffClient(socketPath: path, verifier: verifier))
    }

    public func start() {
        store.onPromptedUnlock = { [weak self] in
            self?.offerKeyToApp()
        }
        store.observeKeyOffers { [weak self] in
            guard let self else {
                return
            }
            self.track { [weak self] in
                _ = await self?.unlockFromApp()
            }
        }
    }

    public func unlockFromApp(while isWanted: () -> Bool = { true }) async -> Bool {
        guard store.status == .locked,
              let account = store.keyHandoffAccount,
              let intake = store.beginKeyIntake(for: account)
        else {
            return false
        }
        let client = self.client
        let race = DeadlineRace<TakenKey>()
        let deadline = self.deadline
        let request: @Sendable () -> Void = {
            let value = try? client.requestKey(for: account) { key -> TakenKey in
                guard race.claim() else {
                    throw KeyHandoffError.refused
                }
                return TakenKey(snapshot: try VaultStore.takeKey(key, into: intake))
            }
            race.finish(value)
        }
        let taken = await race.wait {
            onOwnThread(request)
            Task.detached {
                try? await Task.sleep(for: deadline)
                race.expire()
            }
        }
        return store.completeKeyIntake(intake, snapshot: isWanted() ? taken?.snapshot : nil)
    }

    public func offerKeyToApp() {
        guard let account = store.keyHandoffAccount,
              let key = try? store.giveKey(for: account)
        else {
            return
        }
        let mark = store.lockArrivals
        let client = self.client
        track { [weak self] in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                onOwnThread {
                    try? client.handOver(key, for: account)
                    continuation.resume()
                }
            }
            guard let self else {
                return
            }
            if self.store.lockArrivals != mark || self.store.status != .unlocked {
                self.store.rebroadcastLock()
            } else {
                self.store.noteKeyGiven()
            }
        }
    }

    func settle() async {
        while let pending = offers.values.first {
            await pending.value
        }
    }

    private func track(_ work: @escaping @MainActor @Sendable () async -> Void) {
        nextOffer &+= 1
        let token = nextOffer
        offers[token] = Task { [weak self] in
            await work()
            self?.offers[token] = nil
        }
    }
}

extension NativeMessagingDispatcher {
    @MainActor
    public static func host(
        store: VaultStore,
        callerOrigin: String?,
        link: () -> KeyHandoffHostLink?
    ) -> NativeMessagingDispatcher {
        guard callerOrigin == NativeMessagingManifestInstaller.fixedAllowedOrigin, let link = link() else {
            return NativeMessagingDispatcher(store: store)
        }
        link.start()
        return NativeMessagingDispatcher(store: store) {
            await link.unlockFromApp()
        }
    }
}

@MainActor
public enum KeyHandoffAppLink {
    public static func live(store: VaultStore) -> KeyHandoffListener? {
        guard let path = KeyHandoffLocation.socketPath(for: store.environment),
              let verifier = try? KeyHandoffPeerVerifier.forCurrentProcess()
        else {
            return nil
        }
        return start(store: store, socketPath: path, verifier: verifier)
    }

    public static func start(store: VaultStore, socketPath: String, verifier: KeyHandoffPeerVerifier) -> KeyHandoffListener? {
        let listener = KeyHandoffListener(
            socketPath: socketPath,
            verifier: verifier,
            endpoint: VaultKeyHandoffEndpoint(store: store)
        )
        guard (try? listener.start()) != nil else {
            return nil
        }
        store.onPromptedUnlock = { [weak store] in
            store?.postKeyOffer()
        }
        return listener
    }
}
#endif
