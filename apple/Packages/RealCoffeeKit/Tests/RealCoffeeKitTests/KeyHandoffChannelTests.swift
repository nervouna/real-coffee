#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import RealCoffeeKit

private let keyBytes = Data("KEYBYTES-0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRS".utf8)
private let accountA = KeychainAccountMetadata(baseUrl: "https://vault.example", email: "a@example.com", deviceId: "device-1")
private let accountB = KeychainAccountMetadata(baseUrl: "https://vault.example", email: "b@example.com", deviceId: "device-1")

private final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []

    func append(_ value: Value) {
        lock.withLock { stored.append(value) }
    }

    var values: [Value] {
        lock.withLock { stored }
    }
}

private final class TestEndpoint: KeyHandoffEndpoint, @unchecked Sendable {
    let account: KeychainAccountMetadata?
    let importFailure: KeyHandoffError?
    let exported = Recorder<KeyHandoffSecret>()
    let imported = Recorder<KeyHandoffSecret>()
    let importedBytes = Recorder<[UInt8]>()

    init(account: KeychainAccountMetadata?, importFailure: KeyHandoffError? = nil) {
        self.account = account
        self.importFailure = importFailure
    }

    func currentAccount() -> KeychainAccountMetadata? {
        account
    }

    func exportUserKey(for account: KeychainAccountMetadata) throws -> KeyHandoffSecret {
        let secret = KeyHandoffSecret(copying: keyBytes)
        exported.append(secret)
        return secret
    }

    func importUserKey(_ key: KeyHandoffSecret, for account: KeychainAccountMetadata) throws {
        imported.append(key)
        if let importFailure {
            throw importFailure
        }
        importedBytes.append(key.withUnsafeBytes { Array($0) })
    }
}

private struct FailingReader: KeyHandoffPeerSignatureReading {
    func signature(ofPeer token: audit_token_t) throws -> KeyHandoffPeerSignature {
        throw KeyHandoffError.peerRejected
    }
}

private struct FixedReader: KeyHandoffPeerSignatureReading {
    let signature: KeyHandoffPeerSignature

    func signature(ofPeer token: audit_token_t) throws -> KeyHandoffPeerSignature {
        signature
    }
}

private struct RecordingReader: KeyHandoffPeerSignatureReading {
    let pids: Recorder<pid_t>

    func signature(ofPeer token: audit_token_t) throws -> KeyHandoffPeerSignature {
        pids.append(pid_t(bitPattern: token.val.5))
        return try CodeSignaturePeerReader().signature(ofPeer: token)
    }
}

private let signedTeam = "T7976FL2LP"

private func makeSocketPath() -> String {
    "/tmp/rckh-\(UUID().uuidString.prefix(8)).sock"
}

private func selfAdmittingVerifier(pids: Recorder<pid_t> = Recorder()) throws -> KeyHandoffPeerVerifier {
    let own = try CodeSignaturePeerReader().ownSignature()
    return KeyHandoffPeerVerifier(
        policy: KeyHandoffPeerPolicy(teamIdentifier: own.teamIdentifier, identifiers: [own.identifier]),
        reader: RecordingReader(pids: pids)
    )
}

private func signature(
    _ identifier: String,
    team: String?,
    hardenedRuntime: Bool = true,
    getTaskAllow: Bool = false
) -> KeyHandoffPeerSignature {
    KeyHandoffPeerSignature(
        identifier: identifier,
        teamIdentifier: team,
        hardenedRuntime: hardenedRuntime,
        getTaskAllow: getTaskAllow
    )
}

private func signedVerifier(reading peer: KeyHandoffPeerSignature) -> KeyHandoffPeerVerifier {
    KeyHandoffPeerVerifier(policy: .signed(teamIdentifier: signedTeam), reader: FixedReader(signature: peer))
}

private func rejectingVerifiers() -> [KeyHandoffPeerVerifier] {
    [
        KeyHandoffPeerVerifier(policy: .signed(teamIdentifier: signedTeam), reader: FailingReader()),
        signedVerifier(reading: signature("io.damao.realcoffee.dev", team: nil, hardenedRuntime: false, getTaskAllow: true)),
        signedVerifier(reading: signature("io.damao.realcoffee.dev.autofill", team: signedTeam)),
    ]
}

private func debuggableVerifiers() -> [KeyHandoffPeerVerifier] {
    [
        signedVerifier(reading: signature("io.damao.realcoffee", team: signedTeam, hardenedRuntime: false)),
        signedVerifier(reading: signature("io.damao.realcoffee.native-messaging-host", team: signedTeam, getTaskAllow: true)),
        signedVerifier(
            reading: signature("io.damao.realcoffee.autofill", team: signedTeam, hardenedRuntime: false, getTaskAllow: true)
        ),
    ]
}

private func localPath(_ descriptor: Int32, peer: Bool) -> String? {
    var address = sockaddr_un()
    var length = socklen_t(MemoryLayout<sockaddr_un>.size)
    let status = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
            peer ? getpeername(descriptor, generic, &length) : getsockname(descriptor, generic, &length)
        }
    }
    guard status == 0, address.sun_family == sa_family_t(AF_UNIX) else {
        return nil
    }
    return withUnsafeBytes(of: &address.sun_path) { raw in
        String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
}

private func channelDescriptors(at path: String) -> (listening: [Int32], connected: [Int32]) {
    var listening: [Int32] = []
    var connected: [Int32] = []
    for descriptor in 0..<getdtablesize() {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else {
            continue
        }
        let local = localPath(descriptor, peer: false)
        let remote = localPath(descriptor, peer: true)
        if local == path, remote == nil {
            listening.append(descriptor)
        } else if local == path || remote == path {
            connected.append(descriptor)
        }
    }
    return (listening, connected)
}

private func waitUntil(_ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if condition() {
            return true
        }
        usleep(1000)
    }
    return condition()
}

private func socketFileExists(at path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
}

private func expectExchange(through client: KeyHandoffClient) {
    do {
        let received = try client.requestKey(for: accountA) { key in
            key.withUnsafeBytes { Data($0) }
        }
        #expect(received == keyBytes)
    } catch {
        Issue.record("exchange failed: \(error)")
    }
}

private func expectRejectedOnBothEnds(_ verifiers: [KeyHandoffPeerVerifier]) throws {
    for rejecting in verifiers {
        let path = makeSocketPath()
        let endpoint = TestEndpoint(account: accountA)
        let listener = KeyHandoffListener(socketPath: path, verifier: rejecting, endpoint: endpoint)
        try listener.start()
        defer { listener.stop() }
        let client = KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier())

        var used = false
        #expect(throws: (any Error).self) {
            try client.requestKey(for: accountA) { _ in used = true }
        }
        #expect(!used)
        #expect(endpoint.exported.values.isEmpty)

        let handed = KeyHandoffSecret(copying: keyBytes)
        #expect(throws: (any Error).self) {
            try client.handOver(handed, for: accountA)
        }
        #expect(endpoint.imported.values.isEmpty)
        #expect(handed.isWiped)
    }

    for rejecting in verifiers {
        let path = makeSocketPath()
        let endpoint = TestEndpoint(account: accountA)
        let listener = KeyHandoffListener(socketPath: path, verifier: try selfAdmittingVerifier(), endpoint: endpoint)
        try listener.start()
        defer { listener.stop() }
        let client = KeyHandoffClient(socketPath: path, verifier: rejecting)

        var used = false
        #expect(throws: KeyHandoffError.peerRejected) {
            try client.requestKey(for: accountA) { _ in used = true }
        }
        #expect(!used)

        let handed = KeyHandoffSecret(copying: keyBytes)
        #expect(throws: KeyHandoffError.peerRejected) {
            try client.handOver(handed, for: accountA)
        }
        #expect(handed.isWiped)
        #expect(endpoint.exported.values.isEmpty)
        #expect(endpoint.imported.values.isEmpty)
    }
}

private func errorText(_ error: any Error) -> String {
    "\(error) \(String(reflecting: error)) \(error.localizedDescription)"
}

private func expectNoKeyText(in error: any Error) {
    let text = errorText(error)
    let raw = String(decoding: keyBytes, as: UTF8.self)
    let hex = keyBytes.map { String(format: "%02x", $0) }.joined()
    #expect(!text.contains(raw))
    #expect(!text.contains(String(raw.prefix(16))))
    #expect(!text.contains(hex))
    #expect(!text.contains(keyBytes.base64EncodedString()))
}

private final class RogueListener: @unchecked Sendable {
    let path: String
    private let descriptor: Int32

    init(path: String) throws {
        self.path = path
        var address = try KeyHandoffSocket.address(for: path)
        descriptor = try KeyHandoffSocket.makeStream()
        unlink(path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
    }

    deinit {
        close(descriptor)
        unlink(path)
    }

    func serveOnce(_ body: @escaping @Sendable (borrowing KeyHandoffSocket) throws -> Void) -> DispatchGroup {
        let group = DispatchGroup()
        let listening = descriptor
        group.enter()
        Thread {
            defer { group.leave() }
            let accepted = accept(listening, nil, nil)
            guard accepted >= 0 else {
                return
            }
            let socket = KeyHandoffSocket(descriptor: accepted)
            guard (try? socket.configure()) != nil else {
                return
            }
            try? body(socket)
        }.start()
        return group
    }
}

@Suite(.serialized)
struct KeyHandoffChannelTests {
    @Test
    func realEndpointsCompleteBothExchanges() throws {
        let path = makeSocketPath()
        let listenerPids = Recorder<pid_t>()
        let clientPids = Recorder<pid_t>()
        let endpoint = TestEndpoint(account: accountA)
        let listener = KeyHandoffListener(
            socketPath: path,
            verifier: try selfAdmittingVerifier(pids: listenerPids),
            endpoint: endpoint
        )
        try listener.start()
        defer { listener.stop() }
        let client = KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier(pids: clientPids))

        let received = try client.requestKey(for: accountA) { key in
            key.withUnsafeBytes { Data($0) }
        }
        #expect(received == keyBytes)

        try client.handOver(KeyHandoffSecret(copying: keyBytes), for: accountA)
        #expect(endpoint.importedBytes.values == [Array(keyBytes)])

        #expect(listenerPids.values == [getpid(), getpid()])
        #expect(clientPids.values == [getpid(), getpid()])
    }

    @Test
    func invariant1RejectedPeerGetsNoKeyAndSendsNoneThatIsUsed() throws {
        try expectRejectedOnBothEnds(rejectingVerifiers())
    }

    @Test
    func invariant1PolicyTrustsDevIdentitiesOnlyBetweenUnsignedBuilds() throws {
        let signed = KeyHandoffPeerPolicy.signed(teamIdentifier: signedTeam)
        let canonical = signature("io.damao.realcoffee.autofill", team: signedTeam)
        #expect(signed.admits(canonical))
        #expect(!signed.admits(signature("io.damao.realcoffee", team: "OTHERTEAM1")))
        #expect(!signed.admits(signature("io.damao.realcoffee", team: nil)))
        for dev in KeyHandoffPeerPolicy.developmentIdentifiers {
            #expect(!signed.admits(signature(dev, team: signedTeam)))
            #expect(!signed.admits(signature(dev, team: nil)))
            #expect(KeyHandoffPeerPolicy.unsigned.admits(signature(dev, team: nil)))
            #expect(KeyHandoffPeerPolicy.unsigned.admits(signature(dev, team: nil, hardenedRuntime: false, getTaskAllow: true)))
            #expect(!KeyHandoffPeerPolicy.unsigned.admits(signature(dev, team: signedTeam)))
        }
        #expect(!KeyHandoffPeerPolicy.unsigned.admits(signature("io.damao.realcoffee", team: nil)))
        #expect(throws: KeyHandoffError.peerRejected) {
            try KeyHandoffPeerPolicy.forOwnSignature(signature("io.damao.realcoffee.dev", team: signedTeam))
        }
        #expect(throws: KeyHandoffError.peerRejected) {
            try KeyHandoffPeerPolicy.forOwnSignature(signature("io.damao.realcoffee", team: nil))
        }
        #expect(try KeyHandoffPeerPolicy.forOwnSignature(canonical) == signed)
        #expect(throws: KeyHandoffError.peerRejected) {
            try KeyHandoffPeerVerifier.forCurrentProcess()
        }
    }

    @Test
    func invariant4DebuggableSignedPeerGetsNoKeyAndSendsNoneThatIsUsed() throws {
        let signed = KeyHandoffPeerPolicy.signed(teamIdentifier: signedTeam)
        for identifier in KeyHandoffPeerPolicy.canonicalIdentifiers {
            #expect(signed.admits(signature(identifier, team: signedTeam)))
            #expect(!signed.admits(signature(identifier, team: signedTeam, hardenedRuntime: false)))
            #expect(!signed.admits(signature(identifier, team: signedTeam, getTaskAllow: true)))
        }
        try expectRejectedOnBothEnds(debuggableVerifiers())
    }

    @Test
    func invariant4RuntimePropertiesFailClosed() throws {
        let runtime = UInt32(0x10000)
        let getTaskAllow = UInt32(0x4)
        let clean: [String: Any] = ["com.apple.security.application-groups": ["group.io.damao.realcoffee"]]
        let read = CodeSignaturePeerReader.runtimeProperties
        #expect(read(runtime, runtime, clean) == (true, false))
        #expect(read(runtime, runtime, clean.merging(["com.apple.security.get-task-allow": false]) { $1 }) == (true, false))
        #expect(read(runtime, runtime, clean.merging(["com.apple.security.get-task-allow": true]) { $1 }) == (true, true))
        #expect(read(runtime, runtime, clean.merging(["com.apple.security.get-task-allow": "yes"]) { $1 }) == (true, true))
        #expect(read(runtime, runtime | getTaskAllow, clean) == (true, true))
        #expect(read(runtime, runtime, nil) == (true, true))
        #expect(read(runtime, nil, clean) == (false, true))
        #expect(read(nil, runtime, clean) == (false, false))
        #expect(read(0, runtime, clean) == (false, false))
        #expect(read(runtime, 0, clean) == (false, false))

        let own = try CodeSignaturePeerReader().ownSignature()
        #expect(!own.hardenedRuntime)
        #expect(own.getTaskAllow)
    }

    @Test
    func invariant4ChannelDescriptorsCloseOnExec() throws {
        let path = makeSocketPath()
        let listener = KeyHandoffListener(
            socketPath: path,
            verifier: try selfAdmittingVerifier(),
            endpoint: TestEndpoint(account: accountA)
        )
        try listener.start()
        defer { listener.stop() }
        let client = try KeyHandoffSocket.connect(to: path)

        #expect(waitUntil { channelDescriptors(at: path).connected.count == 2 })
        let descriptors = channelDescriptors(at: path)
        #expect(descriptors.listening.count == 1)
        #expect(descriptors.connected.contains(client.descriptor))
        for descriptor in descriptors.listening + descriptors.connected {
            #expect(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0)
        }
    }

    @Test
    func invariant5ListenerStoppedAndStartedAgainStaysReachable() throws {
        let path = makeSocketPath()
        let listener = KeyHandoffListener(
            socketPath: path,
            verifier: try selfAdmittingVerifier(),
            endpoint: TestEndpoint(account: accountA)
        )
        let client = KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier())
        try listener.start()
        for _ in 0..<300 {
            listener.stop()
            try listener.start()
            expectExchange(through: client)
        }
        for _ in 0..<50 {
            try listener.start()
            expectExchange(through: client)
        }
        listener.stop()
        #expect(waitUntil { channelDescriptors(at: path).listening.isEmpty })
        #expect(!socketFileExists(at: path))
    }

    @Test
    func invariant5StoppedListenerLeavesALaterOneReachable() throws {
        for released in [false, true] {
            for _ in 0..<20 {
                let path = makeSocketPath()
                var first: KeyHandoffListener? = KeyHandoffListener(
                    socketPath: path,
                    verifier: try selfAdmittingVerifier(),
                    endpoint: TestEndpoint(account: accountA)
                )
                try first?.start()
                let second = KeyHandoffListener(
                    socketPath: path,
                    verifier: try selfAdmittingVerifier(),
                    endpoint: TestEndpoint(account: accountA)
                )
                try second.start()
                defer { second.stop() }
                if released {
                    first = nil
                } else {
                    first?.stop()
                }
                #expect(waitUntil { channelDescriptors(at: path).listening.count == 1 })
                #expect(socketFileExists(at: path))
                expectExchange(through: KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier()))
            }
        }

        for _ in 0..<20 {
            let path = makeSocketPath()
            let listener = KeyHandoffListener(
                socketPath: path,
                verifier: try selfAdmittingVerifier(),
                endpoint: TestEndpoint(account: accountA)
            )
            try listener.start()
            let other = try RogueListener(path: path)
            listener.stop()
            #expect(waitUntil { channelDescriptors(at: path).listening.count == 1 })
            #expect(socketFileExists(at: path))
            let served = other.serveOnce { socket in
                _ = try socket.receiveHello()
            }
            let connected = try KeyHandoffSocket.connect(to: path)
            try connected.sendHello(KeyHandoffHello(exchange: .requestKey, account: accountA))
            served.wait()
        }
    }

    @Test
    func invariant2ListenerOnAnotherAccountGivesAndTakesNoKey() throws {
        for listenerAccount in [accountB, nil] {
            let path = makeSocketPath()
            let endpoint = TestEndpoint(account: listenerAccount)
            let listener = KeyHandoffListener(socketPath: path, verifier: try selfAdmittingVerifier(), endpoint: endpoint)
            try listener.start()
            defer { listener.stop() }
            let client = KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier())

            var used = false
            #expect(throws: (any Error).self) {
                try client.requestKey(for: accountA) { _ in used = true }
            }
            #expect(!used)
            #expect(endpoint.exported.values.isEmpty)

            let handed = KeyHandoffSecret(copying: keyBytes)
            #expect(throws: (any Error).self) {
                try client.handOver(handed, for: accountA)
            }
            #expect(handed.isWiped)
            #expect(endpoint.imported.values.isEmpty)
        }
    }

    @Test
    func invariant2ListenerRefusesAClientOnAnotherAccountThatSendsAnyway() throws {
        let path = makeSocketPath()
        let endpoint = TestEndpoint(account: accountA)
        let listener = KeyHandoffListener(socketPath: path, verifier: try selfAdmittingVerifier(), endpoint: endpoint)
        try listener.start()
        defer { listener.stop() }

        let requester = try KeyHandoffSocket.connect(to: path)
        try requester.sendHello(KeyHandoffHello(exchange: .requestKey, account: accountB))
        #expect(throws: KeyHandoffError.refused) {
            _ = try requester.receiveHello()
        }

        let sender = try KeyHandoffSocket.connect(to: path)
        try sender.sendHello(KeyHandoffHello(exchange: .handOverKey, account: accountB))
        let pushed = KeyHandoffSecret(copying: keyBytes)
        try? sender.writeKey(pushed)
        #expect(throws: KeyHandoffError.refused) {
            _ = try sender.receiveHello()
        }
        #expect(endpoint.exported.values.isEmpty)
        #expect(endpoint.imported.values.isEmpty)
    }

    @Test
    func invariant2ClientIgnoresAListenerOnAnotherAccount() throws {
        let path = makeSocketPath()
        let rogue = try RogueListener(path: path)
        let client = KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier())

        let served = rogue.serveOnce { socket in
            let hello = try socket.receiveHello()
            try socket.sendHello(KeyHandoffHello(exchange: hello.exchange, account: accountB))
            try socket.writeKey(KeyHandoffSecret(copying: keyBytes))
        }
        var used = false
        #expect(throws: KeyHandoffError.accountMismatch) {
            try client.requestKey(for: accountA) { _ in used = true }
        }
        #expect(!used)
        served.wait()

        let keyFrames = Recorder<Int>()
        let taken = rogue.serveOnce { socket in
            let hello = try socket.receiveHello()
            try socket.sendHello(KeyHandoffHello(exchange: hello.exchange, account: accountB))
            let key = try socket.readKey()
            keyFrames.append(key.count)
        }
        let handed = KeyHandoffSecret(copying: keyBytes)
        #expect(throws: KeyHandoffError.accountMismatch) {
            try client.handOver(handed, for: accountA)
        }
        taken.wait()
        #expect(keyFrames.values.isEmpty)
        #expect(handed.isWiped)
    }

    @Test
    func rogueListenerAcceptingAClientThatAlreadyLeftWritesNothing() throws {
        let path = makeSocketPath()
        let rogue = try RogueListener(path: path)
        do {
            let gone = try KeyHandoffSocket.connect(to: path)
            try gone.sendHello(KeyHandoffHello(exchange: .requestKey, account: accountA))
        }
        let replies = Recorder<KeyHandoffExchange>()
        let served = rogue.serveOnce { socket in
            let hello = try socket.receiveHello()
            replies.append(hello.exchange)
            try socket.sendHello(KeyHandoffHello(exchange: hello.exchange, account: accountB))
        }
        served.wait()
        #expect(replies.values.isEmpty)
    }

    @Test
    func invariant3BuffersAreClearedAfterSuccess() throws {
        let path = makeSocketPath()
        let endpoint = TestEndpoint(account: accountA)
        let listener = KeyHandoffListener(socketPath: path, verifier: try selfAdmittingVerifier(), endpoint: endpoint)
        try listener.start()
        defer { listener.stop() }
        let client = KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier())

        let received = Recorder<KeyHandoffSecret>()
        let matched = try client.requestKey(for: accountA) { key in
            received.append(key)
            return key.withUnsafeBytes { $0.elementsEqual(keyBytes) }
        }
        #expect(matched)
        #expect(received.values.count == 1)
        #expect(received.values.allSatisfy { $0.isWiped })
        #expect(endpoint.exported.values.count == 1)

        let handed = KeyHandoffSecret(copying: keyBytes)
        try client.handOver(handed, for: accountA)
        #expect(endpoint.exported.values.allSatisfy { $0.isWiped })
        #expect(handed.isWiped)
        #expect(endpoint.importedBytes.values == [Array(keyBytes)])
        #expect(endpoint.imported.values.count == 1)
        #expect(endpoint.imported.values.allSatisfy { $0.isWiped })
    }

    @Test
    func invariant3BuffersAreClearedAndErrorsCarryNoKeyAfterFailure() throws {
        let missing = KeyHandoffClient(socketPath: makeSocketPath(), verifier: try selfAdmittingVerifier())
        let unsent = KeyHandoffSecret(copying: keyBytes)
        do {
            try missing.handOver(unsent, for: accountA)
            Issue.record("hand-over without a listener succeeded")
        } catch {
            expectNoKeyText(in: error)
        }
        #expect(unsent.isWiped)

        let path = makeSocketPath()
        let endpoint = TestEndpoint(account: accountA, importFailure: .refused)
        let listener = KeyHandoffListener(socketPath: path, verifier: try selfAdmittingVerifier(), endpoint: endpoint)
        try listener.start()
        defer { listener.stop() }
        let client = KeyHandoffClient(socketPath: path, verifier: try selfAdmittingVerifier())
        let received = Recorder<KeyHandoffSecret>()
        do {
            try client.requestKey(for: accountA) { key in
                received.append(key)
                throw KeyHandoffError.refused
            }
            Issue.record("failing use succeeded")
        } catch {
            expectNoKeyText(in: error)
        }
        #expect(received.values.count == 1)
        #expect(received.values.allSatisfy { $0.isWiped })
        #expect(endpoint.exported.values.count == 1)

        let refused = KeyHandoffSecret(copying: keyBytes)
        do {
            try client.handOver(refused, for: accountA)
            Issue.record("refused hand-over succeeded")
        } catch {
            expectNoKeyText(in: error)
        }
        #expect(endpoint.exported.values.allSatisfy { $0.isWiped })
        #expect(refused.isWiped)
        #expect(endpoint.imported.values.count == 1)
        #expect(endpoint.imported.values.allSatisfy { $0.isWiped })

        for rejecting in rejectingVerifiers() {
            let rejectingClient = KeyHandoffClient(socketPath: path, verifier: rejecting)
            let handed = KeyHandoffSecret(copying: keyBytes)
            do {
                try rejectingClient.handOver(handed, for: accountA)
                Issue.record("hand-over to a rejected listener succeeded")
            } catch {
                expectNoKeyText(in: error)
            }
            #expect(handed.isWiped)
        }

        let mismatched = KeyHandoffSecret(copying: keyBytes)
        do {
            try client.handOver(mismatched, for: accountB)
            Issue.record("hand-over across accounts succeeded")
        } catch {
            expectNoKeyText(in: error)
        }
        #expect(mismatched.isWiped)
    }

    @Test
    func socketPathLongerThanTheAddressIsRejected() {
        let path = "/tmp/" + String(repeating: "a", count: 120)
        #expect(throws: KeyHandoffError.socketPathTooLong) {
            _ = try KeyHandoffSocket.address(for: path)
        }
    }
}
#endif
