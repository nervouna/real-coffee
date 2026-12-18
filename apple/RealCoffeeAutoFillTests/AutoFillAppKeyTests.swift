import AuthenticationServices
import Darwin
import Foundation
@testable import RealCoffeeKit
import Testing

private struct AdmittingReader: KeyHandoffPeerSignatureReading {
    func signature(ofPeer token: audit_token_t) throws -> KeyHandoffPeerSignature {
        KeyHandoffPeerSignature(
            identifier: "io.damao.realcoffee",
            teamIdentifier: "T7976FL2LP",
            hardenedRuntime: true,
            getTaskAllow: false
        )
    }
}

private let admitting = KeyHandoffPeerVerifier(policy: .signed(teamIdentifier: "T7976FL2LP"), reader: AdmittingReader())

private func shortSocketPath() -> String {
    "/tmp/rcaf-\(UUID().uuidString.prefix(8)).sock"
}

private final class FakeApp: KeyHandoffEndpoint, @unchecked Sendable {
    private let account: KeychainAccountMetadata
    private let key: Data?
    private let gate: AutoFillCallGate?
    private let lock = NSLock()
    private var imported: [Data] = []

    init(account: KeychainAccountMetadata, key: Data?, gate: AutoFillCallGate? = nil) {
        self.account = account
        self.key = key
        self.gate = gate
    }

    var importedKeys: [Data] {
        lock.withLock { imported }
    }

    func currentAccount() -> KeychainAccountMetadata? {
        account
    }

    func exportUserKey(for account: KeychainAccountMetadata) throws -> KeyHandoffSecret {
        gate?.pass()
        guard let key else {
            throw KeyHandoffError.refused
        }
        return KeyHandoffSecret(copying: key)
    }

    func importUserKey(_ key: KeyHandoffSecret, for account: KeychainAccountMetadata) throws {
        let bytes = key.withUnsafeBytes { Data($0) }
        lock.withLock { imported.append(bytes) }
    }
}

private final class SilentApp {
    let path = shortSocketPath()
    private let descriptor: Int32

    init() throws {
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard descriptor >= 0, bound == 0, listen(descriptor, 4) == 0 else {
            throw POSIXError(.EADDRNOTAVAIL)
        }
    }

    deinit {
        close(descriptor)
        unlink(path)
    }
}

private final class TestLockNotifier: CrossProcessNotifying, @unchecked Sendable {
    private final class Observation: CrossProcessObservation, @unchecked Sendable {
        func cancel() {}
    }

    private let lock = NSLock()
    private var handlers: [(CrossProcessSignal, @Sendable (UInt64?) -> Void)] = []

    func post(_ signal: CrossProcessSignal, origin: UInt64) {
        let matching = lock.withLock { handlers.filter { $0.0 == signal }.map(\.1) }
        for handler in matching {
            handler(origin)
        }
    }

    func observe(
        _ signal: CrossProcessSignal,
        handler: @escaping @Sendable (UInt64?) -> Void
    ) -> any CrossProcessObservation {
        lock.withLock { handlers.append((signal, handler)) }
        return Observation()
    }
}

@MainActor
private final class LoadingTrace {
    private(set) var values: [Bool] = []
    private let viewModel: AutoFillViewModel

    init(_ viewModel: AutoFillViewModel) {
        self.viewModel = viewModel
        watch()
    }

    private func watch() {
        withObservationTracking {
            _ = viewModel.isLoading
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.record()
            }
        }
    }

    private func record() {
        values.append(viewModel.isLoading)
        watch()
    }
}

@MainActor
private struct AppKeyRig {
    let harness: AutoFillTestHarness
    let responder = MockExtensionResponder()
    let viewModel: AutoFillViewModel
    let controller: CredentialProviderViewController
    let listener: KeyHandoffListener?
    let app: FakeApp?
    let link: KeyHandoffHostLink

    init(
        app: (KeychainAccountMetadata, Data) -> FakeApp?,
        linkPath: String? = nil,
        deadline: Duration = .seconds(5),
        notifier: TestLockNotifier? = nil
    ) async throws {
        harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true, crossProcessNotifier: notifier)
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "quick-1",
                name: "Quick Site",
                username: "quickuser",
                password: "QuickPassword",
                uris: [("https://quick.example", nil)]
            ),
        ]
        try await harness.store.bootstrap()
        let account = try #require(harness.store.keyHandoffAccount)
        let path = shortSocketPath()
        let endpoint = app(account, harness.engine.storedUserKey)
        self.app = endpoint
        if let endpoint {
            let listener = KeyHandoffListener(socketPath: path, verifier: admitting, endpoint: endpoint)
            try listener.start()
            self.listener = listener
        } else {
            listener = nil
        }
        link = KeyHandoffHostLink(
            store: harness.store,
            client: KeyHandoffClient(socketPath: linkPath ?? path, verifier: admitting),
            deadline: deadline
        )
        viewModel = AutoFillViewModel(store: harness.store, appKeyLink: link)
        controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
    }

    func requestPassword() {
        controller.prepareInterfaceToProvideCredential(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "quick.example", type: .domain),
                    user: "quickuser",
                    recordIdentifier: "quick-1"
                )
            )
        )
    }

    func expectLockedWithNothingCompleted() {
        #expect(harness.store.status == .locked)
        #expect(harness.store.items.isEmpty)
        #expect(harness.engine.status() == .locked)
        #expect(responder.completedCredentials.isEmpty)
    }

    func waitUntilSessionEpochMoves(from epoch: UInt64) async throws {
        for _ in 0..<400 {
            if harness.store.sessionEpoch != epoch {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw POSIXError(.ETIMEDOUT)
    }

    func gateTheBiometricKeyRead(_ gate: AutoFillCallGate) {
        let biometrics = harness.biometrics
        harness.keychainBackend.authenticationGate = {
            gate.pass()
            try biometrics.gateKeychainRead()
        }
    }

    func unlockWithMasterPassword() async {
        viewModel.masterPassword = harness.engine.expectedMasterPassword
        await viewModel.unlockWithPassword(responder: responder)
    }

    func expectNothingOffered() async {
        await link.settle()
        #expect(app?.importedKeys == [])
    }

    func tearDown() {
        listener?.stop()
        harness.cleanup()
    }
}

@Suite(.serialized)
@MainActor
struct AutoFillAppKeyTests {
    @Test
    func passwordRequestCompletesWithTheAppsKeyAndNoBiometricCall() async throws {
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1) })
        defer { rig.tearDown() }

        rig.requestPassword()
        await rig.controller.prepareTask?.value

        #expect(rig.harness.store.status == .unlocked)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 1)
        #expect(rig.harness.biometrics.callCount == 0)
        #expect(rig.harness.biometrics.authenticateCallCount == 0)
    }

    @Test
    func invariant1KeyDeliveredAfterALockSignalIsDiscarded() async throws {
        let gate = AutoFillCallGate()
        let notifier = TestLockNotifier()
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1, gate: gate) }, notifier: notifier)
        defer { rig.tearDown() }
        rig.harness.biometrics.nextResult = .failure(.cancelled)

        rig.requestPassword()
        try await gate.waitUntilEntered()
        let epoch = rig.harness.store.sessionEpoch
        notifier.post(.lock, origin: 0xBEEF)
        try await rig.waitUntilSessionEpochMoves(from: epoch)
        gate.open()
        await rig.controller.prepareTask?.value

        rig.expectLockedWithNothingCompleted()
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 1)
        #expect(rig.harness.biometrics.callCount == 1)
    }

    @Test
    func invariant1KeyDeliveredAfterCancelPendingTasksIsDiscarded() async throws {
        let gate = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1, gate: gate) })
        defer { rig.tearDown() }

        rig.requestPassword()
        let pending = try #require(rig.controller.prepareTask)
        try await gate.waitUntilEntered()
        pending.cancel()
        rig.viewModel.abandonPendingCompletions()
        gate.open()
        await pending.value

        rig.expectLockedWithNothingCompleted()
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 1)
        #expect(rig.harness.biometrics.callCount == 0)
    }

    @Test
    func invariant1KeyForARequestSupersededInAReusedProcessIsDiscarded() async throws {
        let gate = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1, gate: gate) })
        defer { rig.tearDown() }
        rig.harness.biometrics.nextResult = .failure(.cancelled)

        rig.requestPassword()
        let superseded = try #require(rig.controller.prepareTask)
        try await gate.waitUntilEntered()
        rig.requestPassword()
        let current = try #require(rig.controller.prepareTask)
        gate.open()
        await superseded.value
        await current.value

        rig.expectLockedWithNothingCompleted()
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 2)
        #expect(rig.harness.biometrics.callCount == 1)
    }

    @Test
    func invariant1KeyForARequestSupersededInAReusedProcessIsDiscardedWhenTheCurrentRequestResolvesFirst() async throws {
        let supersededTake = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1) })
        defer { rig.tearDown() }
        rig.harness.biometrics.nextResult = .failure(.cancelled)
        rig.harness.engine.userKeyUnlockGates = [supersededTake]

        rig.requestPassword()
        let superseded = try #require(rig.controller.prepareTask)
        try await supersededTake.waitUntilEntered()
        rig.requestPassword()
        let current = try #require(rig.controller.prepareTask)
        await current.value
        supersededTake.open()
        await superseded.value

        rig.expectLockedWithNothingCompleted()
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 2)
        #expect(rig.harness.biometrics.callCount == 1)
    }

    @Test
    func invariant1KeyForARequestSupersededInAReusedProcessIsDiscardedWhenItResolvesFirst() async throws {
        let supersededTake = AutoFillCallGate()
        let currentTake = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1) })
        defer { rig.tearDown() }
        rig.harness.biometrics.nextResult = .failure(.cancelled)
        rig.harness.engine.userKeyUnlockGates = [supersededTake, currentTake]

        rig.requestPassword()
        let superseded = try #require(rig.controller.prepareTask)
        try await supersededTake.waitUntilEntered()
        rig.requestPassword()
        let current = try #require(rig.controller.prepareTask)
        try await currentTake.waitUntilEntered()
        supersededTake.open()
        await superseded.value
        currentTake.open()
        await current.value

        rig.expectLockedWithNothingCompleted()
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 2)
        #expect(rig.harness.biometrics.callCount == 1)
    }

    @Test
    func invariant2WithNoAppListeningTheBiometricUnlockStartsWithinTheLimit() async throws {
        let deadline = KeyHandoffHostLink.defaultDeadline
        let rig = try await AppKeyRig(app: { _, _ in nil }, deadline: deadline)
        defer { rig.tearDown() }

        let started = ContinuousClock.now
        rig.requestPassword()
        await rig.controller.prepareTask?.value
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < deadline)
        #expect(rig.harness.biometrics.callCount == 1)
        #expect(rig.harness.store.status == .unlocked)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
    }

    @Test
    func invariant2WithAnAppThatNeverAnswersTheBiometricUnlockStartsAtTheLinksLimit() async throws {
        let silent = try SilentApp()
        let deadline = Duration.milliseconds(300)
        let rig = try await AppKeyRig(app: { _, _ in nil }, linkPath: silent.path, deadline: deadline)
        defer { rig.tearDown() }

        let started = ContinuousClock.now
        rig.requestPassword()
        await rig.controller.prepareTask?.value
        let elapsed = ContinuousClock.now - started

        #expect(elapsed >= deadline)
        #expect(elapsed < .seconds(2))
        #expect(rig.harness.biometrics.callCount == 1)
        #expect(rig.harness.store.status == .unlocked)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
    }

    @Test
    func withoutBiometricUnlockAPasswordRequestCompletesWithTheAppsKey() async throws {
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1) })
        defer { rig.tearDown() }
        rig.harness.biometrics.available = false
        #expect(!rig.harness.store.canUnlockWithBiometrics)

        rig.requestPassword()
        await rig.controller.prepareTask?.value

        #expect(rig.harness.store.status == .unlocked)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 1)
        #expect(rig.harness.biometrics.callCount == 0)
        #expect(rig.harness.biometrics.authenticateCallCount == 0)
        #expect(!rig.viewModel.isLoading)
    }

    @Test
    func withoutBiometricUnlockAndNoAppListeningTheRequestAsksThenEndsAtTheMasterPasswordForm() async throws {
        let rig = try await AppKeyRig(app: { _, _ in nil })
        defer { rig.tearDown() }
        rig.harness.store.isBiometricUnlockEnabled = false
        #expect(!rig.harness.store.canUnlockWithBiometrics)

        rig.requestPassword()
        let trace = LoadingTrace(rig.viewModel)
        let started = ContinuousClock.now
        await rig.controller.prepareTask?.value
        let elapsed = ContinuousClock.now - started

        #expect(trace.values.contains(true))
        #expect(elapsed < KeyHandoffHostLink.defaultDeadline)
        rig.expectLockedWithNothingCompleted()
        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 0)
        #expect(rig.harness.biometrics.callCount == 0)
        #expect(rig.harness.biometrics.authenticateCallCount == 0)
        #expect(!rig.viewModel.hasAttemptedAutoBiometrics)
        #expect(rig.viewModel.errorMessage == nil)
        #expect(!rig.viewModel.isLoading)
    }

    @Test
    func aTouchIDUnlockOffersTheKeyToTheAppOnce() async throws {
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) })
        defer { rig.tearDown() }

        rig.requestPassword()
        await rig.controller.prepareTask?.value
        await rig.link.settle()

        #expect(rig.harness.biometrics.callCount == 1)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(rig.app?.importedKeys == [rig.harness.engine.storedUserKey])
        #expect(rig.harness.engine.exportUserKeyForKeystoreCallCount == 1)
    }

    @Test
    func aMasterPasswordUnlockOffersTheKeyToTheAppOnce() async throws {
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) })
        defer { rig.tearDown() }
        rig.harness.store.isBiometricUnlockEnabled = false

        rig.requestPassword()
        await rig.controller.prepareTask?.value
        await rig.unlockWithMasterPassword()
        await rig.link.settle()

        #expect(rig.harness.store.status == .unlocked)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(rig.app?.importedKeys == [rig.harness.engine.storedUserKey])
    }

    @Test
    func anUnlockByTheAppsKeyOffersNothingBack() async throws {
        let rig = try await AppKeyRig(app: { FakeApp(account: $0, key: $1) })
        defer { rig.tearDown() }

        rig.requestPassword()
        await rig.controller.prepareTask?.value

        #expect(rig.harness.store.status == .unlocked)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        await rig.expectNothingOffered()
        #expect(rig.harness.engine.exportUserKeyForKeystoreCallCount == 0)
    }

    @Test
    func invariant1ATouchIDUnlockThatCompletesAfterAHandledLockSignalOffersNothing() async throws {
        let gate = AutoFillCallGate()
        let notifier = TestLockNotifier()
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) }, notifier: notifier)
        defer { rig.tearDown() }
        rig.gateTheBiometricKeyRead(gate)

        rig.requestPassword()
        try await gate.waitUntilEntered()
        let epoch = rig.harness.store.sessionEpoch
        notifier.post(.lock, origin: 0xBEEF)
        try await rig.waitUntilSessionEpochMoves(from: epoch)
        gate.open()
        await rig.controller.prepareTask?.value

        rig.expectLockedWithNothingCompleted()
        await rig.expectNothingOffered()
    }

    @Test
    func invariant1ATouchIDUnlockThatCompletesAfterALockArrivedOffersNothing() async throws {
        let gate = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) })
        defer { rig.tearDown() }
        rig.gateTheBiometricKeyRead(gate)

        rig.requestPassword()
        try await gate.waitUntilEntered()
        rig.harness.store.noteLockTrigger()
        gate.open()
        await rig.controller.prepareTask?.value

        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 1)
        await rig.expectNothingOffered()
    }

    @Test
    func invariant1ATouchIDUnlockThatCompletesAfterCancelPendingTasksOffersNothing() async throws {
        let gate = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) })
        defer { rig.tearDown() }
        rig.gateTheBiometricKeyRead(gate)

        rig.requestPassword()
        let pending = try #require(rig.controller.prepareTask)
        try await gate.waitUntilEntered()
        pending.cancel()
        rig.viewModel.abandonPendingCompletions()
        gate.open()
        await pending.value

        #expect(rig.harness.engine.unlockWithUserKeyCallCount == 1)
        #expect(rig.responder.completedCredentials.isEmpty)
        await rig.expectNothingOffered()
    }

    @Test
    func invariant1AMasterPasswordUnlockThatCompletesAfterTheRequestWasAbandonedOffersNothing() async throws {
        let gate = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) })
        defer { rig.tearDown() }
        rig.harness.store.isBiometricUnlockEnabled = false
        rig.requestPassword()
        await rig.controller.prepareTask?.value
        rig.harness.engine.passwordUnlockGate = gate

        let unlock = Task { await rig.unlockWithMasterPassword() }
        try await gate.waitUntilEntered()
        rig.viewModel.abandonPendingCompletions()
        gate.open()
        await unlock.value

        #expect(rig.responder.completedCredentials.isEmpty)
        await rig.expectNothingOffered()
    }

    @Test
    func invariant2WithNoAppListeningTheOfferLeavesTheFillWithinTwoSeconds() async throws {
        let rig = try await AppKeyRig(app: { _, _ in nil })
        defer { rig.tearDown() }

        let started = ContinuousClock.now
        rig.requestPassword()
        await rig.controller.prepareTask?.value
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .seconds(2))
        #expect(rig.harness.biometrics.callCount == 1)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(rig.harness.engine.exportUserKeyForKeystoreCallCount == 1)
    }

    @Test
    func invariant2WithAnAppThatNeverAnswersTheOfferLeavesTheFillWithinTwoSeconds() async throws {
        let silent = try SilentApp()
        let rig = try await AppKeyRig(app: { _, _ in nil }, linkPath: silent.path, deadline: .milliseconds(300))
        defer { rig.tearDown() }

        let started = ContinuousClock.now
        rig.requestPassword()
        await rig.controller.prepareTask?.value
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .seconds(2))
        #expect(rig.harness.biometrics.callCount == 1)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(rig.harness.engine.exportUserKeyForKeystoreCallCount == 1)
    }

    @Test
    func invariant1AMasterPasswordUnlockThatCompletesAfterALockArrivedOffersNothing() async throws {
        let gate = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) })
        defer { rig.tearDown() }
        rig.harness.store.isBiometricUnlockEnabled = false
        rig.requestPassword()
        await rig.controller.prepareTask?.value
        rig.harness.engine.passwordUnlockGate = gate

        let unlock = Task { await rig.unlockWithMasterPassword() }
        try await gate.waitUntilEntered()
        rig.harness.store.noteLockTrigger()
        gate.open()
        await unlock.value

        await rig.expectNothingOffered()
    }

    @Test
    func invariant1InAReusedProcessOnlyTheLiveRequestOffersTheKey() async throws {
        let gate = AutoFillCallGate()
        let rig = try await AppKeyRig(app: { account, _ in FakeApp(account: account, key: nil) })
        defer { rig.tearDown() }
        rig.gateTheBiometricKeyRead(gate)

        rig.requestPassword()
        let superseded = try #require(rig.controller.prepareTask)
        try await gate.waitUntilEntered()
        rig.requestPassword()
        let current = try #require(rig.controller.prepareTask)
        try await gate.waitUntilEntered(times: 2)
        gate.open()
        await superseded.value
        await current.value
        await rig.link.settle()

        #expect(rig.harness.biometrics.callCount == 2)
        #expect(rig.responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(rig.app?.importedKeys == [rig.harness.engine.storedUserKey])
    }
}
