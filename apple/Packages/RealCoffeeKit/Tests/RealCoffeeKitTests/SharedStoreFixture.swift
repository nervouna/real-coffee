import Foundation
import Testing
@testable import RealCoffeeKit

final class OneShotGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var entered = 0
    private let holdsFirstPassOnly: Bool

    init(holdsFirstPassOnly: Bool = false) {
        self.holdsFirstPassOnly = holdsFirstPassOnly
    }

    var enteredCount: Int {
        condition.withLock { entered }
    }

    func pass() {
        condition.lock()
        defer { condition.unlock() }
        entered += 1
        condition.broadcast()
        if holdsFirstPassOnly && entered > 1 {
            return
        }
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

    func waitUntilEntered(count: Int = 1) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while enteredCount < count {
            guard ContinuousClock.now < deadline else {
                throw POSIXError(.ETIMEDOUT)
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

final class Watchdog: @unchecked Sendable {
    private let condition = NSCondition()
    private var didFire = false
    private var isCancelled = false

    init(after interval: TimeInterval, _ release: @escaping @Sendable () -> Void) {
        let deadline = Date(timeIntervalSinceNow: interval)
        Thread { [self] in
            condition.lock()
            while !isCancelled && condition.wait(until: deadline) {}
            let fires = !isCancelled
            didFire = fires
            condition.unlock()
            if fires {
                release()
            }
        }.start()
    }

    @discardableResult
    func cancel() -> Bool {
        condition.withLock {
            isCancelled = true
            condition.broadcast()
            return didFire
        }
    }
}

final class InProcessCrossProcessNotifier: CrossProcessNotifying, @unchecked Sendable {
    private final class Observation: CrossProcessObservation, @unchecked Sendable {
        let signal: CrossProcessSignal
        let handler: @Sendable (UInt64?) -> Void
        private let owner: InProcessCrossProcessNotifier
        private let identifier = UUID()

        init(
            signal: CrossProcessSignal,
            handler: @escaping @Sendable (UInt64?) -> Void,
            owner: InProcessCrossProcessNotifier
        ) {
            self.signal = signal
            self.handler = handler
            self.owner = owner
        }

        var id: UUID { identifier }

        func cancel() {
            owner.remove(identifier)
        }
    }

    private let lock = NSLock()
    private var observations: [Observation] = []
    private var isHoldingDeliveries = false
    private var heldDeliveries: [(target: Observation, origin: UInt64?)] = []
    private(set) var postedSignals: [CrossProcessSignal] = []
    var deliversUnknownOrigin = false

    func post(_ signal: CrossProcessSignal) {
        post(signal, origin: 0)
    }

    func post(_ signal: CrossProcessSignal, origin: UInt64) {
        let delivered: UInt64? = (deliversUnknownOrigin || origin == 0) ? nil : origin
        let targets = lock.withLock { () -> [Observation] in
            postedSignals.append(signal)
            let matching = observations.filter { $0.signal == signal }
            guard !isHoldingDeliveries else {
                heldDeliveries += matching.map { (target: $0, origin: delivered) }
                return []
            }
            return matching
        }
        for target in targets {
            target.handler(delivered)
        }
    }

    func holdDeliveries() {
        lock.withLock { isHoldingDeliveries = true }
    }

    func releaseHeldDeliveries() {
        let held = lock.withLock { () -> [(target: Observation, origin: UInt64?)] in
            isHoldingDeliveries = false
            defer { heldDeliveries = [] }
            return heldDeliveries
        }
        for delivery in held {
            delivery.target.handler(delivery.origin)
        }
    }

    func observe(
        _ signal: CrossProcessSignal,
        handler: @escaping @Sendable (UInt64?) -> Void
    ) -> any CrossProcessObservation {
        let observation = Observation(signal: signal, handler: handler, owner: self)
        lock.withLock { observations.append(observation) }
        return observation
    }

    func postedCount(_ signal: CrossProcessSignal) -> Int {
        lock.withLock { postedSignals.filter { $0 == signal }.count }
    }

    fileprivate func remove(_ identifier: UUID) {
        lock.withLock { observations.removeAll { $0.id == identifier } }
    }
}

final class EngineOpenings: @unchecked Sendable {
    private let lock = NSLock()
    private let engines: [MockVaultEngine]
    private var opened = 0

    init(_ engines: [MockVaultEngine]) {
        precondition(!engines.isEmpty)
        self.engines = engines
    }

    func next() -> MockVaultEngine {
        lock.withLock {
            defer { opened += 1 }
            return engines[min(opened, engines.count - 1)]
        }
    }
}

@MainActor
struct SharedStoreFixture {
    let tempDir: URL
    let suiteName: String
    let defaults: UserDefaults
    let keychainBackend = MockKeychainBackend()

    init() {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-shared-\(UUID().uuidString)", isDirectory: true)
        suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    func makeStore(
        engine: MockVaultEngine = MockVaultEngine(),
        factoryGate: OneShotGate? = nil,
        notifier: (any CrossProcessNotifying)? = nil,
        legacyDirectories: [URL] = []
    ) -> VaultStore {
        makeStore(opening: [engine], factoryGate: factoryGate, notifier: notifier, legacyDirectories: legacyDirectories)
    }

    func makeStore(
        opening engines: [MockVaultEngine],
        factoryGate: OneShotGate? = nil,
        notifier: (any CrossProcessNotifying)? = nil,
        legacyDirectories: [URL] = []
    ) -> VaultStore {
        let openings = EngineOpenings(engines)
        var environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        environment.legacyStorageDirectories = legacyDirectories
        let keychain = KeychainStore(
            service: environment.keychainService,
            accessGroup: environment.keychainAccessGroup,
            backend: keychainBackend
        )
        let biometrics = MockBiometricAuthenticator()
        biometrics.attach(to: keychainBackend)
        return VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            userDefaults: defaults,
            engineFactory: { _, _, _, _ in
                let opened = openings.next()
                factoryGate?.pass()
                return opened
            },
            crossProcessNotifier: notifier
        )
    }

    func signIn(_ store: VaultStore) async throws {
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await store.settleBiometricKeyOperations()
    }
}
