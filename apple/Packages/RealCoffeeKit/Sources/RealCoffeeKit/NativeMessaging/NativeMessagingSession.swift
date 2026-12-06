import Foundation
import Observation

public enum NativeMessagingHostInput: Sendable, Equatable {
    case frame(Data)
    case endOfInput
    case malformedFrame(NativeMessagingHostErrorCode)
    case terminate
}

public final class NativeMessagingFrameWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.damao.realcoffee.native-messaging.writer")
    private let sink: @Sendable (Data) throws -> Void
    private let onFailure: @Sendable () -> Void
    private var failed = false

    public init(
        sink: @escaping @Sendable (Data) throws -> Void,
        onFailure: @escaping @Sendable () -> Void = {}
    ) {
        self.sink = sink
        self.onFailure = onFailure
    }

    public convenience init(output: FileHandle, onFailure: @escaping @Sendable () -> Void = {}) {
        self.init(sink: { try NativeMessagingCodec.writeFrame($0, to: output) }, onFailure: onFailure)
    }

    public func write(_ payload: Data) {
        queue.async {
            self.deliver(payload)
        }
    }

    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    private func deliver(_ payload: Data) {
        guard !failed else {
            return
        }
        do {
            try sink(payload)
        } catch {
            failed = true
            onFailure()
        }
    }
}

struct NativeMessagingLockPushLedger {
    private var observedStatus: VaultStatus
    private var sessionLocksInFlight = 0

    init(observedStatus: VaultStatus) {
        self.observedStatus = observedStatus
    }

    mutating func sessionLockStarted() {
        sessionLocksInFlight += 1
    }

    mutating func sessionLockFinished(storeStatus: VaultStatus) {
        sessionLocksInFlight -= 1
        observedStatus = storeStatus
    }

    mutating func observe(_ status: VaultStatus) -> Bool {
        let previous = observedStatus
        observedStatus = status
        return previous == .unlocked && status != .unlocked && sessionLocksInFlight == 0
    }
}

@MainActor
public final class NativeMessagingSession {
    private struct PendingRequest {
        let request: NativeMessagingRequest
        let task: Task<Void, Never>
    }

    public typealias RequestHandler = @MainActor (NativeMessagingRequest) async -> NativeMessagingResponse
    public typealias Sleeper = @Sendable (Duration) async throws -> Void

    public nonisolated static let lockedStatusFrame = Data("{\"type\":\"status\",\"status\":\"locked\"}".utf8)
    public nonisolated static let lockSafeMethods: Set<NativeMessagingMethod> = [
        .ping,
        .getStatus,
        .lock,
        .unlockWithBiometrics,
        .unlockWithPassword,
        .sync,
        .generatePassword,
        .generatePassphrase,
    ]

    private let store: VaultStore
    private let writer: NativeMessagingFrameWriter
    private let lockEvents: (any NativeMessagingLockEventSource)?
    private let sleep: Sleeper
    private let handler: RequestHandler
    private let decoder = JSONDecoder()
    private var pending: [UInt64: PendingRequest] = [:]
    private var nextRequestToken: UInt64 = 0
    private var idleTask: Task<Void, Never>?
    private var idleToken: UInt64 = 0
    private var lockPushes = NativeMessagingLockPushLedger(observedStatus: .signedOut)
    private var started = false
    private var finished = false

    public init(
        store: VaultStore,
        writer: NativeMessagingFrameWriter,
        lockEvents: (any NativeMessagingLockEventSource)?,
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
        handler: @escaping RequestHandler
    ) {
        self.store = store
        self.writer = writer
        self.lockEvents = lockEvents
        self.sleep = sleep
        self.handler = handler
    }

    public convenience init(
        store: VaultStore,
        dispatcher: NativeMessagingDispatcher,
        writer: NativeMessagingFrameWriter,
        lockEvents: (any NativeMessagingLockEventSource)?
    ) {
        self.init(store: store, writer: writer, lockEvents: lockEvents) { request in
            await dispatcher.dispatch(request)
        }
    }

    public func run(_ inputs: AsyncStream<NativeMessagingHostInput>) async {
        start()
        for await input in inputs {
            switch input {
            case .frame(let frame):
                receive(frame)
            case .malformedFrame(let code):
                writer.write(NativeMessagingHostServer.errorFrame(code))
                await finish()
                return
            case .endOfInput, .terminate:
                await finish()
                return
            }
        }
        await finish()
    }

    public func handle(_ event: NativeMessagingLockEvent) async {
        guard !finished else {
            return
        }
        await lockStore()
        push()
    }

    private func start() {
        guard !started else {
            return
        }
        started = true
        lockPushes = NativeMessagingLockPushLedger(observedStatus: store.status)
        observeStatus()
        if store.status == .unlocked {
            scheduleIdleTimer()
        }
        lockEvents?.start { [weak self] event in
            self?.lockEventReceived(event)
        }
    }

    private func finish() async {
        guard !finished else {
            return
        }
        finished = true
        lockEvents?.stop()
        if store.status == .unlocked {
            await lockStore()
        }
        cancelIdleTimer()
        writer.write(Self.lockedStatusFrame)
        await writer.flush()
    }

    private func lockEventReceived(_ event: NativeMessagingLockEvent) {
        failPendingRequests()
        Task {
            await handle(event)
        }
    }

    private func receive(_ frame: Data) {
        guard !finished else {
            return
        }
        guard let request = try? decoder.decode(NativeMessagingRequest.self, from: frame) else {
            send(NativeMessagingDispatcher.invalidPayloadResponse(for: frame))
            return
        }
        if request.isUserActivity {
            recordUserActivity()
        }
        nextRequestToken &+= 1
        let token = nextRequestToken
        let task = Task {
            let response = await handler(request)
            complete(token, with: response)
        }
        pending[token] = PendingRequest(request: request, task: task)
    }

    private func complete(_ token: UInt64, with response: NativeMessagingResponse) {
        guard pending.removeValue(forKey: token) != nil else {
            return
        }
        send(response)
    }

    private func failPendingRequests() {
        for (token, entry) in pending where !Self.isLockSafe(entry.request) {
            pending.removeValue(forKey: token)
            entry.task.cancel()
            send(.failure(id: entry.request.id, code: .locked, message: "Vault is locked."))
        }
    }

    private static func isLockSafe(_ request: NativeMessagingRequest) -> Bool {
        guard let method = NativeMessagingMethod(rawValue: request.method) else {
            return false
        }
        return lockSafeMethods.contains(method)
    }

    private func send(_ response: NativeMessagingResponse) {
        guard !finished else {
            return
        }
        writer.write(NativeMessagingDispatcher.encode(response))
    }

    private func push() {
        guard !finished else {
            return
        }
        writer.write(Self.lockedStatusFrame)
    }

    private func lockStore() async {
        failPendingRequests()
        cancelIdleTimer()
        lockPushes.sessionLockStarted()
        try? await store.lock()
        lockPushes.sessionLockFinished(storeStatus: store.status)
    }

    private func recordUserActivity() {
        guard store.status == .unlocked else {
            return
        }
        store.recordUserActivity()
        scheduleIdleTimer()
    }

    private func scheduleIdleTimer() {
        cancelIdleTimer()
        let seconds = store.idleAutoLockTimeoutSeconds
        guard seconds > 0 else {
            return
        }
        let token = idleToken
        let sleep = self.sleep
        idleTask = Task { [weak self] in
            do {
                try await sleep(.seconds(seconds))
            } catch {
                return
            }
            await self?.idleTimerFired(token)
        }
    }

    private func cancelIdleTimer() {
        idleToken &+= 1
        idleTask?.cancel()
        idleTask = nil
    }

    private func idleTimerFired(_ token: UInt64) async {
        guard token == idleToken, !finished else {
            return
        }
        idleTask = nil
        guard store.status == .unlocked else {
            return
        }
        await lockStore()
        push()
    }

    private func observeStatus() {
        withObservationTracking {
            _ = store.status
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.statusWillChange()
            }
        }
    }

    private func statusWillChange() {
        guard !finished else {
            return
        }
        if store.status == .unlocked {
            failPendingRequests()
        }
        observeStatus()
        Task {
            statusDidChange()
        }
    }

    private func statusDidChange() {
        let current = store.status
        let newlyLocked = lockPushes.observe(current)
        if current == .unlocked {
            if idleTask == nil {
                scheduleIdleTimer()
            }
            return
        }
        cancelIdleTimer()
        if newlyLocked {
            push()
        }
    }
}
