#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import RealCoffeeKit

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

private final class SilentListener {
    let path: String
    private let descriptor: Int32

    init() throws {
        path = "/tmp/rcsl-\(UUID().uuidString.prefix(8)).sock"
        var address = try KeyHandoffSocket.address(for: path)
        descriptor = try KeyHandoffSocket.makeStream()
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
    }

    deinit {
        close(descriptor)
        unlink(path)
    }
}

private final class AckDroppingRelay: @unchecked Sendable {
    let path: String
    private let descriptor: Int32

    init() throws {
        path = "/tmp/rcdr-\(UUID().uuidString.prefix(8)).sock"
        var address = try KeyHandoffSocket.address(for: path)
        descriptor = try KeyHandoffSocket.makeStream()
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
    }

    deinit {
        close(descriptor)
        unlink(path)
    }

    func relayOnce(to appPath: String, holdingAt gate: OneShotGate, ending: HandoverEnding) -> Bool {
        do {
            let host = try KeyHandoffSocket.accept(on: descriptor)
            try host.configure()
            let hello = try host.receiveHello()
            let app = try KeyHandoffSocket.connect(to: appPath)
            try app.sendHello(hello)
            try host.sendHello(try app.receiveHello())
            let key = try host.readKey()
            defer { key.wipe() }
            try app.writeKey(key)
            guard try app.readHeader(expecting: .done, maximumLength: 0) == 0 else {
                return false
            }
            switch ending {
            case .beforeTheLock:
                _ = consume host
                gate.pass()
            case .afterTheLock:
                gate.pass()
                _ = consume host
            }
            return true
        } catch {
            return false
        }
    }
}

private final class StallingListener: @unchecked Sendable {
    let path: String
    private let descriptor: Int32

    init() throws {
        path = "/tmp/rcst-\(UUID().uuidString.prefix(8)).sock"
        var address = try KeyHandoffSocket.address(for: path)
        descriptor = try KeyHandoffSocket.makeStream()
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(descriptor, 64) == 0 else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
    }

    deinit {
        close(descriptor)
        unlink(path)
    }

    func stall(_ count: Int, until gate: OneShotGate) {
        let listening = descriptor
        for _ in 0..<count {
            Thread {
                let accepted = accept(listening, nil, nil)
                guard accepted >= 0 else {
                    return
                }
                let socket = KeyHandoffSocket(descriptor: accepted)
                guard (try? socket.configure()) != nil else {
                    return
                }
                gate.pass()
                _ = consume socket
            }.start()
        }
    }
}

private final class TaskRecordingReader: KeyHandoffPeerSignatureReading, @unchecked Sendable {
    private let lock = NSLock()
    private var inTask: [Bool] = []

    var calls: [Bool] {
        lock.withLock { inTask }
    }

    func signature(ofPeer token: audit_token_t) throws -> KeyHandoffPeerSignature {
        let running = withUnsafeCurrentTask { $0 != nil }
        lock.withLock { inTask.append(running) }
        return try AdmittingReader().signature(ofPeer: token)
    }
}

private enum HandoverEnding: CaseIterable {
    case beforeTheLock
    case afterTheLock
}

private enum PullTrigger: CaseIterable {
    case hostRequest
    case appOffer
}

@MainActor
private final class BuildCount {
    var value = 0
}

private let otherCallerOrigins: [String?] = [
    "chrome-extension://abcdefghijklmnopabcdefghijklmnop/",
    String(NativeMessagingManifestInstaller.fixedAllowedOrigin.dropLast()),
    "",
    nil,
]

private enum LockActor: CaseIterable {
    case broadcast
    case ownLock
    case sleepOrScreenTrigger
}

@MainActor
private struct Pair {
    let fixture = SharedStoreFixture()
    let appEngine = MockVaultEngine()
    let hostEngine = MockVaultEngine()
    let appNotifier = InProcessCrossProcessNotifier()
    let hostNotifier: InProcessCrossProcessNotifier
    let app: VaultStore
    let host: VaultStore
    let socketPath = "/tmp/rcku-\(UUID().uuidString.prefix(8)).sock"
    let listener: KeyHandoffListener
    let link: KeyHandoffHostLink
    let linkBuilds = BuildCount()
    let dispatcher: NativeMessagingDispatcher

    init(
        sharedNotifier: Bool = false,
        deadline: Duration = .seconds(5),
        linkPath: String? = nil,
        callerOrigin: String? = NativeMessagingManifestInstaller.fixedAllowedOrigin
    ) async throws {
        hostNotifier = sharedNotifier ? appNotifier : InProcessCrossProcessNotifier()
        app = fixture.makeStore(engine: appEngine, notifier: appNotifier)
        host = fixture.makeStore(engine: hostEngine, notifier: hostNotifier)
        try await fixture.signIn(app)
        try await fixture.signIn(host)
        listener = try #require(KeyHandoffAppLink.start(store: app, socketPath: socketPath, verifier: admitting))
        link = KeyHandoffHostLink(
            store: host,
            client: KeyHandoffClient(socketPath: linkPath ?? socketPath, verifier: admitting),
            deadline: deadline
        )
        let link = self.link
        let linkBuilds = self.linkBuilds
        dispatcher = NativeMessagingDispatcher.host(store: host, callerOrigin: callerOrigin) {
            linkBuilds.value += 1
            return link
        }
    }

    var hostBiometrics: MockBiometricAuthenticator {
        host.biometricAuthenticator as! MockBiometricAuthenticator
    }

    func lockQuietly(_ store: VaultStore) async throws {
        try await store.lock()
        await app.settleCrossProcessSignals()
        await host.settleCrossProcessSignals()
    }

    func tearDown() {
        listener.stop()
        fixture.tearDown()
    }

    func unlockRequest() async -> NativeMessagingResponse {
        await dispatcher.dispatch(NativeMessagingRequest(id: "u", method: "unlockWithBiometrics"))
    }

    func forwardLocks(from source: InProcessCrossProcessNotifier, after count: Int, to target: InProcessCrossProcessNotifier) {
        for _ in count..<source.postedCount(.lock) {
            target.post(.lock, origin: 0xA11)
        }
    }

    func apply(_ actor: LockActor, to store: VaultStore, through notifier: InProcessCrossProcessNotifier) async throws {
        switch actor {
        case .broadcast:
            notifier.post(.lock, origin: 0xBEEF)
        case .ownLock:
            try await store.lock()
        case .sleepOrScreenTrigger:
            store.noteLockTrigger()
        }
    }
}

private func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread { continuation.resume(returning: work()) }.start()
    }
}

private func handOver(_ key: Data, to path: String, account: KeychainAccountMetadata) async -> Bool {
    await onOwnThread {
        let client = KeyHandoffClient(socketPath: path, verifier: admitting)
        return (try? client.handOver(KeyHandoffSecret(copying: key), for: account)) != nil
    }
}

@Suite(.serialized)
@MainActor
struct KeyHandoffUnlockTests {
    @Test
    func invariant1KeyArrivingAfterALockLeavesTheHostLocked() async throws {
        for actor in LockActor.allCases {
            let pair = try await Pair()
            defer { pair.tearDown() }
            try await pair.lockQuietly(pair.host)
            let gate = OneShotGate()
            pair.hostEngine.userKeyGate = gate

            let pulling = Task { await pair.link.unlockFromApp() }
            try await gate.waitUntilEntered()
            try await pair.apply(actor, to: pair.host, through: pair.hostNotifier)
            gate.open()

            #expect(await pulling.value == false)
            await pair.host.settleCrossProcessSignals()
            #expect(pair.host.status == .locked)
            #expect(pair.host.items.isEmpty)
            #expect(pair.hostEngine.status() == .locked)
            #expect(pair.app.status == .unlocked)
        }
    }

    @Test
    func invariant1KeyArrivingAfterALockLeavesTheAppLocked() async throws {
        for actor in LockActor.allCases {
            let pair = try await Pair()
            defer { pair.tearDown() }
            try await pair.lockQuietly(pair.app)
            let account = try #require(pair.app.keyHandoffAccount)
            let gate = OneShotGate()
            pair.appEngine.userKeyGate = gate

            let pushing = Task { await handOver(pair.hostEngine.storedUserKey, to: pair.socketPath, account: account) }
            try await gate.waitUntilEntered()
            try await pair.apply(actor, to: pair.app, through: pair.appNotifier)
            gate.open()

            #expect(await pushing.value == false)
            await pair.app.settleCrossProcessSignals()
            #expect(pair.app.status == .locked)
            #expect(pair.app.items.isEmpty)
            #expect(pair.appEngine.status() == .locked)
        }
    }

    @Test
    func invariant1KeyArrivingWhileALockIsUnderwayIsRefused() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        let account = try #require(pair.app.keyHandoffAccount)
        let gate = OneShotGate()
        pair.appEngine.lockGate = gate

        let locking = Task { try await pair.app.lock() }
        try await gate.waitUntilEntered()
        #expect(pair.app.status == .locked)
        #expect(await handOver(pair.hostEngine.storedUserKey, to: pair.socketPath, account: account) == false)
        gate.open()
        try await locking.value

        #expect(pair.appEngine.unlockWithUserKeyCalls.isEmpty)
        #expect(pair.app.status == .locked)
        #expect(pair.app.items.isEmpty)
        #expect(pair.appEngine.status() == .locked)
    }

    @Test
    func invariant1LockDuringAHandoverWhoseAcknowledgementIsLostLocksTheAppAgain() async throws {
        for ending in HandoverEnding.allCases {
            let relay = try AckDroppingRelay()
            let pair = try await Pair(linkPath: relay.path)
            defer { pair.tearDown() }
            try await pair.lockQuietly(pair.host)
            try await pair.lockQuietly(pair.app)
            pair.appNotifier.post(.lock, origin: 0xBEEF)
            await pair.app.settleCrossProcessSignals()
            let appPath = pair.socketPath
            let gate = OneShotGate()
            let relaying = Task.detached {
                await onOwnThread { relay.relayOnce(to: appPath, holdingAt: gate, ending: ending) }
            }

            try await pair.host.unlockWithPassword("MasterPassword!2026")
            try await gate.waitUntilEntered()
            #expect(pair.app.status == .unlocked)
            if ending == .beforeTheLock {
                await pair.link.settle()
            }
            let locksBefore = pair.hostNotifier.postedCount(.lock)
            pair.hostNotifier.post(.lock, origin: 0xBEEF)
            await pair.host.settleCrossProcessSignals()
            #expect(pair.host.status == .locked)
            gate.open()
            #expect(await relaying.value)
            await pair.link.settle()
            await pair.host.settleCrossProcessSignals()
            pair.forwardLocks(from: pair.hostNotifier, after: locksBefore + 1, to: pair.appNotifier)
            await pair.app.settleCrossProcessSignals()

            #expect(pair.appEngine.unlockWithUserKeyCalls == [pair.hostEngine.storedUserKey])
            #expect(pair.hostNotifier.postedCount(.lock) == locksBefore + 2)
            #expect(pair.app.status == .locked)
            #expect(pair.app.items.isEmpty)
            #expect(pair.appEngine.status() == .locked)
            #expect(pair.host.status == .locked)
        }
    }

    @Test
    func invariant1LockReachingTheTakerBeforeTheGiverLeavesBothLocked() async throws {
        for trigger in PullTrigger.allCases {
            let pair = try await Pair()
            defer { pair.tearDown() }
            try await pair.lockQuietly(pair.host)
            if trigger == .appOffer {
                try await pair.lockQuietly(pair.app)
            }
            pair.hostNotifier.post(.lock, origin: 0xBEEF)
            await pair.host.settleCrossProcessSignals()

            switch trigger {
            case .hostRequest:
                #expect(await pair.link.unlockFromApp())
            case .appOffer:
                try await pair.app.unlockWithPassword("MasterPassword!2026")
                #expect(pair.appNotifier.postedCount(.keyOffered) == 1)
                pair.hostNotifier.post(.keyOffered, origin: 0xA99)
                await pair.link.settle()
            }
            #expect(pair.host.status == .unlocked)
            #expect(pair.app.status == .unlocked)

            let appLocksBefore = pair.appNotifier.postedCount(.lock)
            pair.appNotifier.post(.lock, origin: 0xBEEF)
            await pair.app.settleCrossProcessSignals()
            pair.forwardLocks(from: pair.appNotifier, after: appLocksBefore + 1, to: pair.hostNotifier)
            await pair.host.settleCrossProcessSignals()

            #expect(pair.app.status == .locked)
            #expect(pair.appEngine.status() == .locked)
            #expect(pair.host.status == .locked)
            #expect(pair.host.items.isEmpty)
            #expect(pair.hostEngine.status() == .locked)
        }
    }

    @Test
    func invariant2LockedAppAnswersNoKeyAndTheHostPrompts() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.app)
        try await pair.lockQuietly(pair.host)

        #expect(await pair.link.unlockFromApp() == false)
        #expect(pair.host.status == .locked)
        #expect(pair.hostEngine.unlockWithUserKeyCalls.isEmpty)

        let response = await pair.unlockRequest()
        #expect(response.ok)
        #expect(pair.hostBiometrics.callCount == 1)
        #expect(pair.host.status == .unlocked)
    }

    @Test
    func invariant2AppTakesAKeyOnlyWhileLockedAndAWrongOneChangesNothing() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        let account = try #require(pair.app.keyHandoffAccount)

        #expect(await handOver(pair.hostEngine.storedUserKey, to: pair.socketPath, account: account) == false)
        #expect(pair.appEngine.unlockWithUserKeyCalls.isEmpty)

        try await pair.lockQuietly(pair.app)
        let epoch = pair.app.sessionEpoch
        let locks = pair.appEngine.lockCallCount
        let wrong = Data(repeating: 0x17, count: 64)

        #expect(await handOver(wrong, to: pair.socketPath, account: account) == false)
        await pair.app.settleCrossProcessSignals()
        #expect(pair.appEngine.unlockWithUserKeyCalls == [wrong])
        #expect(pair.app.status == .locked)
        #expect(pair.app.sessionEpoch == epoch)
        #expect(pair.appEngine.lockCallCount == locks)
        #expect(pair.appEngine.status() == .locked)
        #expect(pair.app.items.isEmpty)
    }

    @Test
    func invariant3HostWithNoAppFallsThroughToThePromptWithinTheLimit() async throws {
        let deadline = Duration.seconds(1)
        let pair = try await Pair(deadline: deadline, linkPath: "/tmp/rcnone-\(UUID().uuidString.prefix(8)).sock")
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.host)

        let started = ContinuousClock.now
        let response = await pair.unlockRequest()
        #expect(ContinuousClock.now - started < deadline)
        #expect(response.ok)
        #expect(pair.hostBiometrics.callCount == 1)
        #expect(pair.host.status == .unlocked)
    }

    @Test
    func invariant3HostWithASilentAppFallsThroughToThePromptWithinTheLimit() async throws {
        let silent = try SilentListener()
        let deadline = Duration.milliseconds(300)
        let pair = try await Pair(deadline: deadline, linkPath: silent.path)
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.host)

        let started = ContinuousClock.now
        let response = await pair.unlockRequest()
        let elapsed = ContinuousClock.now - started
        #expect(elapsed >= deadline)
        #expect(elapsed < .seconds(3))
        #expect(response.ok)
        #expect(pair.hostBiometrics.callCount == 1)
        #expect(pair.host.status == .unlocked)
        #expect(pair.hostEngine.unlockWithUserKeyCalls.count == 1)
    }

    @Test
    func invariant4KeylessIntakeThenALockLeavesTheEarlierIntakesEngineLocked() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.host)
        let gate = OneShotGate()
        pair.hostEngine.holdNextListFolders(at: gate)

        let earlier = Task { await pair.link.unlockFromApp() }
        try await gate.waitUntilEntered()
        #expect(pair.hostEngine.status() == .unlocked)
        try await pair.lockQuietly(pair.app)
        #expect(await pair.link.unlockFromApp() == false)
        pair.hostNotifier.post(.lock, origin: 0xBEEF)
        await pair.host.settleCrossProcessSignals()
        gate.open()

        #expect(await earlier.value == false)
        #expect(pair.host.status == .locked)
        #expect(pair.host.items.isEmpty)
        #expect(pair.hostEngine.status() == .locked)
    }

    @Test
    func invariant4LaterIntakeFailingAfterTheEngineUnlockedLeavesStoreAndEngineAgreeing() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.app)
        let account = try #require(pair.app.keyHandoffAccount)

        let earlier = try #require(pair.app.beginKeyIntake(for: account))
        let snapshot = try VaultStore.takeKey(KeyHandoffSecret(copying: pair.hostEngine.storedUserKey), into: earlier)
        #expect(snapshot != nil)
        pair.appEngine.failNextListFolders(with: .VaultLocked)
        #expect(await handOver(pair.hostEngine.storedUserKey, to: pair.socketPath, account: account) == false)
        _ = pair.app.completeKeyIntake(earlier, snapshot: snapshot)
        await pair.app.settleCrossProcessSignals()

        #expect(pair.appEngine.unlockWithUserKeyCalls.count == 2)
        #expect((pair.app.status == .unlocked) == (pair.appEngine.status() == .unlocked))
    }

    @Test
    func invariant4FailedPasswordUnlockDuringAnIntakeThatALockRejectsLeavesTheEngineLocked() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.host)
        let gate = OneShotGate()
        pair.hostEngine.holdNextListFolders(at: gate)

        let intake = Task { await pair.link.unlockFromApp() }
        try await gate.waitUntilEntered()
        #expect(pair.hostEngine.status() == .unlocked)
        await #expect(throws: FfiError.self) {
            try await pair.host.unlockWithPassword("not the master password")
        }
        pair.hostNotifier.post(.lock, origin: 0xBEEF)
        await pair.host.settleCrossProcessSignals()
        gate.open()

        #expect(await intake.value == false)
        #expect(pair.host.status == .locked)
        #expect(pair.host.items.isEmpty)
        #expect(pair.hostEngine.status() == .locked)
    }

    @Test
    func unlockedAppUnlocksTheHostWithoutAPrompt() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.host)
        pair.hostBiometrics.nextResult = .failure(.cancelled)

        let response = await pair.unlockRequest()
        #expect(response.ok)
        #expect(try response.decodeResult(NativeVaultStatusResult.self).status == "unlocked")
        #expect(pair.host.status == .unlocked)
        #expect(pair.hostBiometrics.callCount == 0)
        #expect(pair.hostBiometrics.authenticateCallCount == 0)
    }

    @Test
    func hostPasswordUnlockUnlocksTheApp() async throws {
        let pair = try await Pair()
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.app)
        try await pair.lockQuietly(pair.host)

        let response = await pair.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "p",
                method: "unlockWithPassword",
                params: .object(["masterPassword": .string("MasterPassword!2026")])
            )
        )
        #expect(response.ok)
        await pair.link.settle()
        #expect(pair.host.status == .unlocked)
        #expect(pair.app.status == .unlocked)
        #expect(pair.appEngine.unlockWithUserKeyCalls == [pair.hostEngine.storedUserKey])
    }

    @Test
    func invariant5HostForAnotherOriginUnlocksByTouchIDWithoutAskingTheApp() async throws {
        for origin in otherCallerOrigins {
            let pair = try await Pair(callerOrigin: origin)
            defer { pair.tearDown() }
            try await pair.lockQuietly(pair.host)
            #expect(pair.app.status == .unlocked)
            let exports = pair.appEngine.exportUserKeyCallCount

            let response = await pair.unlockRequest()
            #expect(response.ok)
            #expect(pair.hostBiometrics.callCount == 1)
            #expect(pair.host.status == .unlocked)
            #expect(pair.linkBuilds.value == 0)
            #expect(pair.appEngine.exportUserKeyCallCount == exports)
        }
    }

    @Test
    func invariant5HostForAnotherOriginTakesNoKeyTheAppOffers() async throws {
        for origin in otherCallerOrigins {
            let pair = try await Pair(sharedNotifier: true, callerOrigin: origin)
            defer { pair.tearDown() }
            try await pair.lockQuietly(pair.host)
            #expect(pair.app.status == .locked)

            try await pair.app.unlockWithPassword("MasterPassword!2026")
            await pair.host.settleCrossProcessSignals()
            await pair.link.settle()
            #expect(pair.app.status == .unlocked)
            #expect(pair.host.status == .locked)
            #expect(pair.host.items.isEmpty)
            #expect(pair.hostEngine.status() == .locked)
            #expect(pair.hostEngine.unlockWithUserKeyCalls.isEmpty)
            #expect(pair.hostBiometrics.authenticateCallCount == 0)
            #expect(pair.linkBuilds.value == 0)
        }
    }

    @Test
    func invariant5HostForTheFixedOriginExchangesTheKeyBothWays() async throws {
        let pulling = try await Pair(callerOrigin: NativeMessagingManifestInstaller.fixedAllowedOrigin)
        defer { pulling.tearDown() }
        try await pulling.lockQuietly(pulling.host)
        let response = await pulling.unlockRequest()
        #expect(response.ok)
        #expect(pulling.host.status == .unlocked)
        #expect(pulling.hostBiometrics.callCount == 0)
        #expect(pulling.linkBuilds.value == 1)

        let offered = try await Pair(sharedNotifier: true, callerOrigin: NativeMessagingManifestInstaller.fixedAllowedOrigin)
        defer { offered.tearDown() }
        try await offered.lockQuietly(offered.host)
        try await offered.app.unlockWithPassword("MasterPassword!2026")
        await offered.link.settle()
        #expect(offered.app.status == .unlocked)
        #expect(offered.host.status == .unlocked)
        #expect(offered.hostEngine.status() == .unlocked)
        #expect(offered.hostBiometrics.authenticateCallCount == 0)
    }

    @Test
    func offersStalledByASilentAppHoldNoCooperativeThread() async throws {
        let stalling = try StallingListener()
        let pair = try await Pair()
        defer { pair.tearDown() }
        let reader = TaskRecordingReader()
        let link = KeyHandoffHostLink(
            store: pair.host,
            client: KeyHandoffClient(
                socketPath: stalling.path,
                verifier: KeyHandoffPeerVerifier(policy: .signed(teamIdentifier: "T7976FL2LP"), reader: reader)
            )
        )
        let offers = 2
        let gate = OneShotGate()
        defer { gate.open() }
        stalling.stall(offers, until: gate)

        for _ in 0..<offers {
            link.offerKeyToApp()
        }
        try await gate.waitUntilEntered(count: offers)
        gate.open()
        await link.settle()
        #expect(reader.calls == Array(repeating: false, count: offers))
        #expect(pair.host.status == .unlocked)
    }

    @Test
    func appUnlockOffersTheKeyToALockedHost() async throws {
        let pair = try await Pair(sharedNotifier: true)
        defer { pair.tearDown() }
        try await pair.lockQuietly(pair.host)
        #expect(pair.app.status == .locked)

        try await pair.app.unlockWithPassword("MasterPassword!2026")
        await pair.link.settle()
        #expect(pair.app.status == .unlocked)
        #expect(pair.host.status == .unlocked)
        #expect(pair.hostBiometrics.authenticateCallCount == 0)
    }
}
#endif
