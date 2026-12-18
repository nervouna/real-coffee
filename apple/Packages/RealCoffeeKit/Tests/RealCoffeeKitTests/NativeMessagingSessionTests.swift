import Foundation
import Testing
@testable import RealCoffeeKit
#if os(macOS)
import AppKit
#endif

final class RecordingFrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Data] = []

    var frames: [Data] {
        lock.withLock { stored }
    }

    func append(_ frame: Data) {
        lock.withLock { stored.append(frame) }
    }
}

@MainActor
final class FakeLockEventSource: NativeMessagingLockEventSource {
    private var handler: (@MainActor @Sendable (NativeMessagingLockEvent) -> Void)?
    private(set) var stopCount = 0

    var isStarted: Bool {
        handler != nil
    }

    func start(_ handler: @escaping @MainActor @Sendable (NativeMessagingLockEvent) -> Void) {
        self.handler = handler
    }

    func stop() {
        stopCount += 1
        handler = nil
    }

    func fire(_ event: NativeMessagingLockEvent) {
        handler?(event)
    }
}

final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var requested = 0

    var sleepCount: Int {
        lock.withLock { requested }
    }

    func sleep(_ duration: Duration) async throws {
        await withCheckedContinuation { continuation in
            lock.withLock {
                requested += 1
                waiters.append(continuation)
            }
        }
    }

    func elapseOldest() {
        let next = lock.withLock { waiters.isEmpty ? nil : waiters.removeFirst() }
        next?.resume()
    }

    func elapseAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

@MainActor
final class AsyncGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    var waitingCount: Int {
        waiters.count
    }

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

@MainActor
final class HandlerProbe {
    let gate = AsyncGate()
    private let gatedMethods: Set<String>
    private var finished: [(id: NativeMessagingRequestId?, response: NativeMessagingResponse)] = []

    init(gating gatedMethods: Set<String> = []) {
        self.gatedMethods = gatedMethods
    }

    nonisolated func handler(_ dispatcher: NativeMessagingDispatcher) -> NativeMessagingSession.RequestHandler {
        { request in
            await self.run(request, on: dispatcher)
        }
    }

    func dispatched(_ id: String) -> NativeMessagingResponse? {
        finished.first { $0.id == .string(id) }?.response
    }

    private func run(_ request: NativeMessagingRequest, on dispatcher: NativeMessagingDispatcher) async -> NativeMessagingResponse {
        if gatedMethods.contains(request.method) {
            await gate.wait()
        }
        let response = await dispatcher.dispatch(request)
        finished.append((request.id, response))
        return response
    }
}

@MainActor
func eventually<T>(_ probe: () -> T?) async throws -> T {
    let deadline = ContinuousClock.now + .seconds(60)
    while true {
        if let value = probe() {
            return value
        }
        guard ContinuousClock.now < deadline else {
            throw POSIXError(.ETIMEDOUT)
        }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
}

extension NativeMessagingLockPushLedger {
    mutating func pushes(after statuses: [VaultStatus]) -> [Bool] {
        statuses.map { observe($0) }
    }
}

func isStatusPush(_ frame: Data) -> Bool {
    guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
        return false
    }
    return object["type"] as? String == "status"
}

struct VaultFootprint: Equatable {
    let engineItems: [FfiVaultItem]
    let storeItems: [FfiVaultItem]
    let frecency: [String: FfiFrecencyEntry]
    let masterPasswordVerifications: Int
    let userVerifications: Int?
    let passkeyListings: Int
    let passkeySignatures: Int
}

@MainActor
final class SessionHarness {
    static let masterPassword = "MasterPassword!2026"
    static let secretPassword = "session-canary-password-7f3a"
    static let totpSeed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

    let fixture: SharedStoreFixture
    let ownsFixture: Bool
    let notifier: InProcessCrossProcessNotifier
    let engine: MockVaultEngine
    let store: VaultStore
    let dispatcher: NativeMessagingDispatcher
    let sink = RecordingFrameSink()
    let lockEvents = FakeLockEventSource()
    let sleeper = ManualSleeper()
    private(set) var session: NativeMessagingSession!
    private let inputs: AsyncStream<NativeMessagingHostInput>
    private let continuation: AsyncStream<NativeMessagingHostInput>.Continuation
    private var runTask: Task<Void, Never>?

    init(
        unlocked: Bool = false,
        handler: ((NativeMessagingDispatcher) -> NativeMessagingSession.RequestHandler)? = nil
    ) async throws {
        fixture = SharedStoreFixture()
        ownsFixture = true
        notifier = InProcessCrossProcessNotifier()
        engine = MockVaultEngine()
        engine.storedItems = [Self.secretItem()]
        store = fixture.makeStore(engine: engine, notifier: notifier)
        try await fixture.signIn(store)
        if !unlocked {
            try await store.lock()
        }
        dispatcher = NativeMessagingDispatcher(store: store)
        let stream = AsyncStream.makeStream(of: NativeMessagingHostInput.self)
        inputs = stream.stream
        continuation = stream.continuation
        session = makeSession(handler: handler)
    }

    init(newProcessFor original: SessionHarness) async throws {
        fixture = original.fixture
        ownsFixture = false
        notifier = original.notifier
        engine = MockVaultEngine()
        engine.currentStatus = .locked
        engine.storedProfile = original.engine.storedProfile
        engine.storedItems = original.engine.storedItems
        store = fixture.makeStore(engine: engine, notifier: notifier)
        try await store.bootstrap()
        dispatcher = NativeMessagingDispatcher(store: store)
        let stream = AsyncStream.makeStream(of: NativeMessagingHostInput.self)
        inputs = stream.stream
        continuation = stream.continuation
        session = makeSession(handler: nil)
    }

    private func makeSession(
        handler: ((NativeMessagingDispatcher) -> NativeMessagingSession.RequestHandler)?
    ) -> NativeMessagingSession {
        let sink = self.sink
        let sleeper = self.sleeper
        let writer = NativeMessagingFrameWriter(sink: { sink.append($0) })
        let dispatcher = self.dispatcher
        let requestHandler: NativeMessagingSession.RequestHandler
        if let handler {
            requestHandler = handler(dispatcher)
        } else {
            requestHandler = { request in await dispatcher.dispatch(request) }
        }
        return NativeMessagingSession(
            store: store,
            writer: writer,
            lockEvents: lockEvents,
            sleep: { try await sleeper.sleep($0) },
            handler: requestHandler
        )
    }

    static func secretItem() -> FfiVaultItem {
        FfiVaultItem(
            id: "item-1",
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: "GitHub",
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: "alice",
                password: secretPassword,
                totp: totpSeed,
                uris: [FfiVaultLoginUri(uri: "https://github.com/login", matchType: nil)],
                passwordRevisionDate: nil,
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    func start() async throws {
        let session = self.session!
        let inputs = self.inputs
        runTask = Task { await session.run(inputs) }
        _ = try await eventually { lockEvents.isStarted ? true : nil }
    }

    func send(
        _ id: String,
        _ method: String,
        params: [String: JSONValue]? = nil,
        userActivity: Bool = false
    ) throws {
        let request = NativeMessagingRequest(
            id: .string(id),
            method: method,
            params: params.map(JSONValue.object),
            userActivity: userActivity ? true : nil
        )
        continuation.yield(.frame(try JSONEncoder().encode(request)))
    }

    func sendRaw(_ frame: Data) {
        continuation.yield(.frame(frame))
    }

    private var unlockCount = 0

    func unlock() async throws {
        unlockCount += 1
        let id = "unlock-\(unlockCount)"
        let sleepsBefore = sleeper.sleepCount
        try send(id, "unlockWithPassword", params: ["masterPassword": .string(Self.masterPassword)], userActivity: true)
        let response = try await response(id)
        #expect(response.ok)
        #expect(store.status == .unlocked)
        _ = try await eventually { sleeper.sleepCount > sleepsBefore ? true : nil }
    }

    func getItem(_ id: String) throws {
        try send(id, "getItem", params: ["id": .string("item-1")])
    }

    var responses: [NativeMessagingResponse] {
        sink.frames.filter { !isStatusPush($0) }.compactMap {
            try? JSONDecoder().decode(NativeMessagingResponse.self, from: $0)
        }
    }

    var pushCount: Int {
        sink.frames.filter(isStatusPush).count
    }

    func response(_ id: String) async throws -> NativeMessagingResponse {
        try await eventually { responses.first { $0.id == .string(id) } }
    }

    func waitForPushes(_ count: Int) async throws {
        _ = try await eventually { pushCount >= count ? true : nil }
    }

    func lockAndUnlockAgain(failing id: String) async throws {
        let pushesBefore = pushCount
        lockEvents.fire(.screenLocked)
        try await waitForPushes(pushesBefore + 1)
        #expect(try await response(id).error?.code == .locked)
        #expect(store.status == .locked)
        try await unlock()
    }

    private var barrierCount = 0

    func drainFrames() async throws {
        barrierCount += 1
        let id = "barrier-\(barrierCount)"
        try send(id, "ping")
        _ = try await response(id)
    }

    func responseCount(_ id: String) -> Int {
        responses.filter { $0.id == .string(id) }.count
    }

    var framesContainSecret: Bool {
        sink.frames.contains { frame in
            let text = String(decoding: frame, as: UTF8.self)
            return text.contains(Self.secretPassword) || text.contains(Self.totpSeed)
        }
    }

    var footprint: VaultFootprint {
        VaultFootprint(
            engineItems: engine.storedItems,
            storeItems: store.items,
            frecency: store.frecency,
            masterPasswordVerifications: engine.verifyMasterPasswordCallCount,
            userVerifications: (store.biometricAuthenticator as? MockBiometricAuthenticator)?.authenticateCallCount,
            passkeyListings: engine.listPasskeysCallCount,
            passkeySignatures: engine.assertPasskeyCallCount
        )
    }

    func validParams(for method: NativeMessagingMethod) async throws -> [String: JSONValue]? {
        switch method {
        case .ping, .getStatus, .lock, .unlockWithBiometrics, .sync, .generatePassword, .generatePassphrase:
            return nil
        case .unlockWithPassword, .verifyMasterPassword:
            return ["masterPassword": .string(Self.masterPassword)]
        case .listItemsForUri:
            return ["uri": .string("https://github.com")]
        case .searchItems:
            return ["query": .string("git")]
        case .getItem:
            return ["id": .string("item-1"), "recordUsage": .bool(true)]
        case .getItemWithMasterPassword:
            return ["id": .string("item-1"), "masterPassword": .string(Self.masterPassword), "recordUsage": .bool(true)]
        case .generateTotp:
            return ["itemId": .string("item-1")]
        case .createItem:
            return ["name": .string("Saved after lock")]
        case .updateItem:
            return ["id": .string("item-1"), "name": .string("Renamed after lock")]
        case .passkeyList:
            _ = try await createPasskey()
            return ["rpId": .string("example.com")]
        case .passkeyCreate:
            return Self.passkeyCreateParams(requireUserVerification: true)
        case .passkeyAssert:
            return Self.passkeyAssertParams(for: try await createPasskey(), requireUserVerification: true)
        }
    }

    static func passkeyCreateParams(requireUserVerification: Bool) -> [String: JSONValue] {
        [
            "rpId": .string("example.com"),
            "userHandle": .string("dXNlci1oYW5kbGUtMQ"),
            "userName": .string("alice@example.com"),
            "challenge": .string("cmVnLWNoYWxsZW5nZS0x"),
            "origin": .string("https://example.com"),
            "requireUserVerification": .bool(requireUserVerification),
        ]
    }

    static func passkeyAssertParams(
        for created: NativePasskeyCreateResult,
        requireUserVerification: Bool
    ) -> [String: JSONValue] {
        [
            "itemId": .string(created.itemId),
            "credentialId": .string(created.rawId),
            "rpId": .string("example.com"),
            "challenge": .string("YXNzZXJ0LWNoYWxsZW5nZS0x"),
            "origin": .string("https://example.com"),
            "requireUserVerification": .bool(requireUserVerification),
        ]
    }

    func createPasskey() async throws -> NativePasskeyCreateResult {
        try send("create-passkey", "passkey_create", params: Self.passkeyCreateParams(requireUserVerification: false))
        return try await response("create-passkey").decodeResult(NativePasskeyCreateResult.self)
    }

    func finish(with input: NativeMessagingHostInput) async {
        continuation.yield(input)
        await runTask?.value
    }

    func tearDown() async {
        continuation.yield(.endOfInput)
        await runTask?.value
        sleeper.elapseAll()
        if ownsFixture {
            fixture.tearDown()
        }
    }
}

@Suite
struct NativeMessagingSessionTests {
    @Test
    @MainActor
    func unlockPersistsAcrossRequestsOnOneHostAndANewHostStartsLocked() async throws {
        let host = try await SessionHarness()
        try await host.start()
        try await host.unlock()

        try host.getItem("get-1")
        let first = try await host.response("get-1")
        #expect(first.ok)
        #expect(try first.decodeResult(NativeVaultItemDetail.self).name == "GitHub")
        try host.getItem("get-2")
        #expect(try await host.response("get-2").ok)

        let secondHost = try await SessionHarness(newProcessFor: host)
        try await secondHost.start()
        try secondHost.send("status", "getStatus")
        let status = try await secondHost.response("status")
        #expect(try status.decodeResult(NativeVaultStatusResult.self).status == "locked")
        try secondHost.getItem("get-b")
        let locked = try await secondHost.response("get-b")
        #expect(!locked.ok)
        #expect(locked.error?.code == .locked)
        #expect(host.store.status == .unlocked)

        await secondHost.tearDown()
        await host.tearDown()
    }

    @Test(arguments: NativeMessagingLockEvent.allCases)
    @MainActor
    func eachLockNotificationLocksThroughTheStoreAndPushesStatus(event: NativeMessagingLockEvent) async throws {
        let host = try await SessionHarness()
        try await host.start()
        try await host.unlock()
        let broadcastsBefore = host.notifier.postedCount(.lock)
        let engineLocksBefore = host.engine.lockCallCount

        host.lockEvents.fire(event)
        try await host.waitForPushes(1)

        #expect(host.store.status == .locked)
        #expect(host.store.items.isEmpty)
        #expect(host.engine.lockCallCount == engineLocksBefore + 1)
        #expect(host.notifier.postedCount(.lock) == broadcastsBefore + 1)
        #expect(host.sink.frames.last == NativeMessagingSession.lockedStatusFrame)
        await host.tearDown()
    }

    @Test
    @MainActor
    func lockEventBetweenTwoRequestsFailsTheSecondAsLocked() async throws {
        let host = try await SessionHarness()
        try await host.start()
        try await host.unlock()

        try host.getItem("before")
        #expect(try await host.response("before").ok)

        host.lockEvents.fire(.screenLocked)
        try await host.waitForPushes(1)

        try host.getItem("after")
        let after = try await host.response("after")
        #expect(!after.ok)
        #expect(after.error?.code == .locked)
        await host.tearDown()
    }

    @Test
    @MainActor
    func lockEventWhileGetItemAwaitsTouchIDFailsItAsLockedThenPushes() async throws {
        let touchID = AsyncGate()
        let host = try await SessionHarness { dispatcher in
            { request in
                let response = await dispatcher.dispatch(request)
                if request.method == "getItem" {
                    await touchID.wait()
                }
                return response
            }
        }
        try await host.start()
        try await host.unlock()

        try host.getItem("straddled")
        _ = try await eventually { touchID.waitingCount > 0 ? true : nil }
        host.lockEvents.fire(.willSleep)
        try await host.waitForPushes(1)

        let straddled = try await host.response("straddled")
        #expect(!straddled.ok)
        #expect(straddled.error?.code == .locked)
        let frames = host.sink.frames
        let responseIndex = try #require(frames.firstIndex { !isStatusPush($0) && String(decoding: $0, as: UTF8.self).contains("straddled") })
        let pushIndex = try #require(frames.firstIndex(where: isStatusPush))
        #expect(responseIndex < pushIndex)

        touchID.open()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(host.responses.filter { $0.id == .string("straddled") }.count == 1)
        #expect(!host.sink.frames.contains { String(decoding: $0, as: UTF8.self).contains(SessionHarness.secretPassword) })
        await host.tearDown()
    }

    @Test
    @MainActor
    func lockEventWhileBiometricUnlockAwaitsTouchIDLeavesTheHostLocked() async throws {
        let host = try await SessionHarness()
        let touchID = OneShotGate()
        host.fixture.keychainBackend.authenticationGate = { touchID.pass() }
        try await host.start()

        try host.send("bio", "unlockWithBiometrics", userActivity: true)
        try await touchID.waitUntilEntered()
        host.lockEvents.fire(.sessionResignedActive)
        try await host.waitForPushes(1)
        touchID.open()

        let unlock = try await host.response("bio")
        if unlock.ok {
            #expect(try unlock.decodeResult(NativeVaultStatusResult.self).status == "locked")
        }
        #expect(host.store.status == .locked)

        try host.getItem("after-bio")
        let after = try await host.response("after-bio")
        #expect(after.error?.code == .locked)
        await host.tearDown()
    }

    @Test
    @MainActor
    func pageRequestsDoNotResetTheIdleTimerButUserActivityDoes() async throws {
        let host = try await SessionHarness()
        try await host.start()
        try await host.unlock()
        #expect(host.sleeper.sleepCount == 1)
        let storeResetsBefore = host.store.idleTimerResetCount

        for index in 0..<5 {
            try host.getItem("page-\(index)")
            try host.send("list-\(index)", "listItemsForUri", params: ["uri": .string("https://github.com")])
            _ = try await host.response("list-\(index)")
        }
        #expect(host.sleeper.sleepCount == 1)
        #expect(host.store.idleTimerResetCount == storeResetsBefore)

        host.sleeper.elapseOldest()
        try await host.waitForPushes(1)
        #expect(host.store.status == .locked)

        try await host.unlock()
        let sleepsAfterUnlock = host.sleeper.sleepCount
        try host.send("activity", "getStatus", userActivity: true)
        _ = try await host.response("activity")
        _ = try await eventually { host.sleeper.sleepCount > sleepsAfterUnlock ? true : nil }
        #expect(host.sleeper.sleepCount == sleepsAfterUnlock + 1)
        #expect(host.store.idleTimerResetCount > storeResetsBefore)

        host.sleeper.elapseOldest()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(host.store.status == .unlocked)
        #expect(host.pushCount == 1)

        host.sleeper.elapseOldest()
        try await host.waitForPushes(2)
        #expect(host.store.status == .locked)
        await host.tearDown()
    }

    @Test(arguments: [NativeMessagingHostInput.endOfInput, .terminate])
    @MainActor
    func endOfInputAndTerminationLockThenExit(input: NativeMessagingHostInput) async throws {
        let host = try await SessionHarness()
        try await host.start()
        try await host.unlock()
        let broadcastsBefore = host.notifier.postedCount(.lock)

        await host.finish(with: input)

        #expect(host.store.status == .locked)
        #expect(host.store.items.isEmpty)
        #expect(host.notifier.postedCount(.lock) == broadcastsBefore + 1)
        #expect(host.lockEvents.stopCount == 1)
        #expect(host.sink.frames.last == NativeMessagingSession.lockedStatusFrame)

        try host.getItem("after-exit")
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(!host.responses.contains { $0.id == .string("after-exit") })
        await host.tearDown()
    }

    @Test
    @MainActor
    func crossProcessLockIsPushedToTheExtension() async throws {
        let host = try await SessionHarness()
        try await host.start()
        try await host.unlock()

        host.notifier.post(.lock)
        await host.store.settleCrossProcessSignals()
        try await host.waitForPushes(1)
        #expect(host.store.status == .locked)
        await host.tearDown()
    }

    @Test
    @MainActor
    func extensionLockRequestPushesStatusAndFailsPendingSecretRequests() async throws {
        let touchID = AsyncGate()
        let host = try await SessionHarness { dispatcher in
            { request in
                let response = await dispatcher.dispatch(request)
                if request.method == "searchItems" {
                    await touchID.wait()
                }
                return response
            }
        }
        try await host.start()
        try await host.unlock()

        try host.send("search", "searchItems", params: ["query": .string("git")])
        _ = try await eventually { touchID.waitingCount > 0 ? true : nil }
        try host.send("lock", "lock")
        let lock = try await host.response("lock")
        #expect(lock.ok)
        #expect(try await host.response("search").error?.code == .locked)
        try await host.waitForPushes(1)
        touchID.open()
        await host.tearDown()
    }

    @Test
    @MainActor
    func aPendingRequestForAnUnknownMethodIsAnsweredLockedByALock() async throws {
        let probe = HandlerProbe(gating: ["notAMethod"])
        let host = try await SessionHarness(handler: probe.handler)
        try await host.start()
        try await host.unlock()

        try host.send("unknown", "notAMethod")
        _ = try await eventually { probe.gate.waitingCount > 0 ? true : nil }
        host.lockEvents.fire(.screenLocked)
        try await host.waitForPushes(1)
        #expect(try await host.response("unknown").error?.code == .locked)
        probe.gate.open()
        try await host.drainFrames()

        #expect(host.responseCount("unknown") == 1)
        await host.tearDown()
    }

    @Test
    @MainActor
    func passkeyCreateAwaitingUserVerificationAcrossLockAndUnlockCreatesNoPasskey() async throws {
        let probe = HandlerProbe()
        let host = try await SessionHarness(handler: probe.handler)
        let biometrics = try #require(host.store.biometricAuthenticator as? MockBiometricAuthenticator)
        let userVerification = AsyncGate()
        biometrics.authenticateGate = { await userVerification.wait() }
        try await host.start()
        try await host.unlock()
        let verificationsBefore = biometrics.authenticateCallCount

        try host.send(
            "create",
            "passkey_create",
            params: SessionHarness.passkeyCreateParams(requireUserVerification: true),
            userActivity: true
        )
        _ = try await eventually { userVerification.waitingCount > 0 ? true : nil }
        try await host.lockAndUnlockAgain(failing: "create")
        userVerification.open()
        let dispatched = try await eventually { probe.dispatched("create") }
        try await host.drainFrames()

        #expect(!dispatched.ok)
        #expect(host.engine.storedItems == [SessionHarness.secretItem()])
        #expect(host.store.items == [SessionHarness.secretItem()])
        #expect(host.responseCount("create") == 1)
        #expect(biometrics.authenticateCallCount == verificationsBefore + 1)
        await host.tearDown()
    }

    @Test
    @MainActor
    func passkeyAssertAwaitingUserVerificationAcrossLockAndUnlockSignsNothing() async throws {
        let probe = HandlerProbe()
        let host = try await SessionHarness(handler: probe.handler)
        let biometrics = try #require(host.store.biometricAuthenticator as? MockBiometricAuthenticator)
        let userVerification = AsyncGate()
        biometrics.authenticateGate = { await userVerification.wait() }
        try await host.start()
        try await host.unlock()
        let created = try await host.createPasskey()
        let itemsBefore = host.engine.storedItems

        try host.send(
            "assert",
            "passkey_assert",
            params: SessionHarness.passkeyAssertParams(for: created, requireUserVerification: true),
            userActivity: true
        )
        _ = try await eventually { userVerification.waitingCount > 0 ? true : nil }
        try await host.lockAndUnlockAgain(failing: "assert")
        userVerification.open()
        let dispatched = try await eventually { probe.dispatched("assert") }
        try await host.drainFrames()

        #expect(!dispatched.ok)
        #expect(host.engine.storedItems == itemsBefore)
        #expect(host.store.frecency[created.itemId] == nil)
        #expect(host.responseCount("assert") == 1)
        await host.tearDown()
    }

    @Test
    @MainActor
    func passkeyAssertInFlightAcrossLockAndUnlockRecordsNoUsage() async throws {
        let probe = HandlerProbe()
        let host = try await SessionHarness(handler: probe.handler)
        try await host.start()
        try await host.unlock()
        let created = try await host.createPasskey()
        let engineCall = OneShotGate()
        host.engine.assertPasskeyGate = engineCall

        try host.send(
            "assert",
            "passkey_assert",
            params: SessionHarness.passkeyAssertParams(for: created, requireUserVerification: false),
            userActivity: true
        )
        try await engineCall.waitUntilEntered()
        try await host.lockAndUnlockAgain(failing: "assert")
        engineCall.open()
        let dispatched = try await eventually { probe.dispatched("assert") }
        try await host.drainFrames()

        #expect(!dispatched.ok)
        #expect(host.store.frecency[created.itemId] == nil)
        #expect(host.responseCount("assert") == 1)
        await host.tearDown()
    }

    @Test(arguments: NativeMessagingMethod.allCases.filter { !NativeMessagingSession.lockSafeMethods.contains($0) })
    @MainActor
    func aRequestHeldAcrossALockAndTheNextUnlockIsAnsweredLockedAndLeavesTheStoreUntouched(
        method: NativeMessagingMethod
    ) async throws {
        let probe = HandlerProbe(gating: [method.rawValue])
        let host = try await SessionHarness(handler: probe.handler)
        try await host.start()
        try await host.unlock()
        let params = try await host.validParams(for: method)
        let before = host.footprint

        try host.send("held", method.rawValue, params: params, userActivity: true)
        _ = try await eventually { probe.gate.waitingCount > 0 ? true : nil }
        try await host.lockAndUnlockAgain(failing: "held")
        probe.gate.open()
        let dispatched = try await eventually { probe.dispatched("held") }
        try await host.drainFrames()

        #expect(dispatched.error?.code == .locked)
        #expect(dispatched.result == nil)
        #expect(host.responseCount("held") == 1)
        #expect(host.footprint == before)
        #expect(!host.framesContainSecret)

        try host.send("fresh", method.rawValue, params: params, userActivity: true)
        #expect(try await host.response("fresh").ok)
        await host.tearDown()
    }

    @Test(arguments: [
        ("getItemWithMasterPassword", false),
        ("getItemWithMasterPassword", true),
        ("verifyMasterPassword", false),
    ])
    @MainActor
    func aLockFiredWhileTheMasterPasswordIsVerifiedWinsOverTheVerification(method: String, unlockAgain: Bool) async throws {
        let probe = HandlerProbe()
        let host = try await SessionHarness(handler: probe.handler)
        var protected = SessionHarness.secretItem()
        protected.id = "protected-1"
        protected.reprompt = 1
        host.engine.storedItems.append(protected)
        try await host.start()
        try await host.unlock()
        let verification = OneShotGate()
        host.engine.verifyGate = verification

        try host.send(
            "verify-race",
            method,
            params: ["id": .string("protected-1"), "masterPassword": .string(SessionHarness.masterPassword)],
            userActivity: true
        )
        try await verification.waitUntilEntered()
        let pushesBefore = host.pushCount
        host.lockEvents.fire(.screenLocked)
        try await host.waitForPushes(pushesBefore + 1)
        if unlockAgain {
            try await host.unlock()
        }
        verification.open()
        let dispatched = try await eventually { probe.dispatched("verify-race") }
        try await host.drainFrames()

        #expect(!dispatched.ok)
        #expect(dispatched.error?.code == .locked)
        #expect(!String(decoding: NativeMessagingDispatcher.encode(dispatched), as: UTF8.self).contains(SessionHarness.secretPassword))
        #expect(try await host.response("verify-race").error?.code == .locked)
        #expect(host.responseCount("verify-race") == 1)
        #expect(!host.framesContainSecret)
        #expect(host.store.status == (unlockAgain ? .unlocked : .locked))
        await host.tearDown()
    }

    @Test
    func aSessionLockIsPushedOnceWhetherItsStatusChangeIsObservedBeforeOrAfterItFinishes() {
        var observedFirst = NativeMessagingLockPushLedger(observedStatus: .unlocked)
        observedFirst.sessionLockStarted()
        let pushedWhileLocking = observedFirst.observe(.locked)
        observedFirst.sessionLockFinished(storeStatus: .locked)

        var observedLate = NativeMessagingLockPushLedger(observedStatus: .unlocked)
        observedLate.sessionLockStarted()
        observedLate.sessionLockFinished(storeStatus: .locked)
        let pushedAfterLocking = observedLate.observe(.locked)

        #expect(!pushedWhileLocking)
        #expect(!pushedAfterLocking)
        for var ledger in [observedFirst, observedLate] {
            #expect(ledger.pushes(after: [.unlocked, .locked]) == [false, true])
        }
    }

    @Test
    func aLockTheSessionDidNotStartIsPushedOnce() {
        var ledger = NativeMessagingLockPushLedger(observedStatus: .unlocked)
        #expect(ledger.pushes(after: [.locked, .locked, .unlocked, .locked, .signedOut]) == [true, false, false, true, false])
    }

    @Test
    @MainActor
    func pushedFramesCarryNoIdAndAreNotResponses() throws {
        let object = try #require(
            try JSONSerialization.jsonObject(with: NativeMessagingSession.lockedStatusFrame) as? [String: Any]
        )
        #expect(object.keys.sorted() == ["status", "type"])
        #expect(object["type"] as? String == "status")
        #expect(object["status"] as? String == "locked")
    }

    @Test
    func requestsWithoutUserActivityAreNotActivity() throws {
        let decoder = JSONDecoder()
        let missing = try decoder.decode(NativeMessagingRequest.self, from: Data(#"{"id":"1","method":"getItem"}"#.utf8))
        let explicitFalse = try decoder.decode(
            NativeMessagingRequest.self,
            from: Data(#"{"id":"2","method":"getItem","userActivity":false}"#.utf8)
        )
        let active = try decoder.decode(
            NativeMessagingRequest.self,
            from: Data(#"{"id":"3","method":"getItem","userActivity":true}"#.utf8)
        )
        #expect(!missing.isUserActivity)
        #expect(!explicitFalse.isUserActivity)
        #expect(active.isUserActivity)
    }

    @Test
    @MainActor
    func invalidPayloadIsAnsweredAndServingContinues() async throws {
        let host = try await SessionHarness()
        try await host.start()

        host.sendRaw(Data(#"{"id":"bad","method":42}"#.utf8))
        let invalid = try await host.response("bad")
        #expect(invalid.error?.code == .invalidRequest)
        try host.send("ping", "ping")
        #expect(try await host.response("ping").ok)
        await host.tearDown()
    }

    @Test
    func frameWriterNeverInterleavesConcurrentFrames() async throws {
        let pipe = Pipe()
        let writer = NativeMessagingFrameWriter(output: pipe.fileHandleForWriting)
        let reader = pipe.fileHandleForReading
        let collected = Task {
            try await BlockingWork.run { () -> [Data] in
                var frames: [Data] = []
                while let frame = try NativeMessagingCodec.readFrame(from: reader) {
                    frames.append(frame)
                }
                return frames
            }
        }

        var expected: [Data] = []
        for index in 0..<24 {
            let filler = String(repeating: String(UnicodeScalar(UInt8(65 + index % 26))), count: 150_000 + index * 997)
            expected.append(Data("{\"id\":\"rc-\(index)\",\"ok\":true,\"result\":\"\(filler)\"}".utf8))
            expected.append(NativeMessagingSession.lockedStatusFrame)
        }
        let payloads = expected
        await withTaskGroup(of: Void.self) { group in
            for payload in payloads {
                group.addTask { writer.write(payload) }
            }
        }
        await writer.flush()
        try pipe.fileHandleForWriting.close()

        let frames = try await collected.value
        #expect(frames.count == expected.count)
        #expect(frames.sorted { $0.count < $1.count } == expected.sorted { $0.count < $1.count })
    }

    @Test
    @MainActor
    func oversizedFrameWritesFrameTooLargeLocksAndExits() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let notifier = InProcessCrossProcessNotifier()
        let store = fixture.makeStore(notifier: notifier)
        try await fixture.signIn(store)
        let input = Pipe()
        let output = Pipe()

        var length = UInt32(NativeMessagingCodec.maxFrameSize + 1)
        let header = withUnsafeBytes(of: &length) { Data($0) }
        try input.fileHandleForWriting.write(contentsOf: header)

        await NativeMessagingHostServer.run(
            store: store,
            dispatcher: NativeMessagingDispatcher(store: store),
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting,
            lockEvents: FakeLockEventSource(),
            terminationSignal: nil
        )
        try output.fileHandleForWriting.close()

        let error = try #require(try NativeMessagingCodec.readFrame(from: output.fileHandleForReading))
        #expect(String(decoding: error, as: UTF8.self) == "{\"ok\":false,\"error\":\"frameTooLarge\"}")
        #expect(try NativeMessagingCodec.readFrame(from: output.fileHandleForReading) == NativeMessagingSession.lockedStatusFrame)
        #expect(try NativeMessagingCodec.readFrame(from: output.fileHandleForReading) == nil)
        #expect(store.status == .locked)
        #expect(notifier.postedCount(.lock) == 1)
        try input.fileHandleForWriting.close()
    }

    @Test
    @MainActor
    func truncatedFrameWritesMalformedFrameLocksAndExits() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let store = fixture.makeStore()
        try await fixture.signIn(store)
        let input = Pipe()
        let output = Pipe()

        var length = UInt32(100)
        var bytes = withUnsafeBytes(of: &length) { Data($0) }
        bytes.append(Data("{\"id\"".utf8))
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()

        await NativeMessagingHostServer.run(
            store: store,
            dispatcher: NativeMessagingDispatcher(store: store),
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting,
            lockEvents: nil,
            terminationSignal: nil
        )
        try output.fileHandleForWriting.close()

        let error = try #require(try NativeMessagingCodec.readFrame(from: output.fileHandleForReading))
        #expect(String(decoding: error, as: UTF8.self) == "{\"ok\":false,\"error\":\"malformedFrame\"}")
        #expect(try NativeMessagingCodec.readFrame(from: output.fileHandleForReading) == NativeMessagingSession.lockedStatusFrame)
        #expect(store.status == .locked)
    }

    @Test
    @MainActor
    func stdinEndOfFileAfterRequestsLocksAndExits() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let store = fixture.makeStore()
        try await fixture.signIn(store)
        let input = Pipe()
        let output = Pipe()

        try NativeMessagingCodec.writeFrame(Data(#"{"id":"s","method":"getStatus"}"#.utf8), to: input.fileHandleForWriting)
        try input.fileHandleForWriting.close()

        await NativeMessagingHostServer.run(
            store: store,
            dispatcher: NativeMessagingDispatcher(store: store),
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting,
            lockEvents: nil,
            terminationSignal: nil
        )
        try output.fileHandleForWriting.close()

        var frames: [Data] = []
        while let frame = try NativeMessagingCodec.readFrame(from: output.fileHandleForReading) {
            frames.append(frame)
        }
        #expect(frames.last == NativeMessagingSession.lockedStatusFrame)
        #expect(store.status == .locked)
    }

    #if os(macOS)
    @Test
    @MainActor
    func systemLockEventSourceMapsTheThreeNotifications() async throws {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let source = SystemLockEventSource(workspaceCenter: workspace, distributedCenter: distributed)
        var received: [NativeMessagingLockEvent] = []
        source.start { received.append($0) }

        distributed.post(name: SystemLockEventSource.screenLockedNotification, object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        workspace.post(name: SystemLockEventSource.screenLockedNotification, object: nil)
        _ = try await eventually { received.count >= 3 ? true : nil }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(received == [.screenLocked, .willSleep, .sessionResignedActive])

        source.stop()
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(received.count == 3)
    }
    #endif
}
