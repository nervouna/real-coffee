#if os(macOS)
import Darwin
import Foundation

public protocol KeyHandoffEndpoint: Sendable {
    func currentAccount() -> KeychainAccountMetadata?
    func exportUserKey(for account: KeychainAccountMetadata) throws -> KeyHandoffSecret
    func importUserKey(_ key: KeyHandoffSecret, for account: KeychainAccountMetadata) throws
}

enum KeyHandoffExchange: String, Codable {
    case requestKey
    case handOverKey
}

struct KeyHandoffHello: Codable {
    let exchange: KeyHandoffExchange
    let account: KeychainAccountMetadata
}

extension KeyHandoffSocket {
    func sendHello(_ hello: KeyHandoffHello) throws {
        try writeFrame(.hello, data: try JSONEncoder().encode(hello))
    }

    func receiveHello() throws -> KeyHandoffHello {
        let data = try readData(expecting: .hello)
        do {
            return try JSONDecoder().decode(KeyHandoffHello.self, from: data)
        } catch {
            throw KeyHandoffError.protocolViolation
        }
    }
}

public struct KeyHandoffClient: Sendable {
    public let socketPath: String
    let verifier: KeyHandoffPeerVerifier

    public init(socketPath: String, verifier: KeyHandoffPeerVerifier) {
        self.socketPath = socketPath
        self.verifier = verifier
    }

    public func requestKey<T>(
        for account: KeychainAccountMetadata,
        _ use: (KeyHandoffSecret) throws -> T
    ) throws -> T {
        let socket = try open(.requestKey, account: account)
        let key = try socket.readKey()
        defer { key.wipe() }
        return try use(key)
    }

    public func handOver(_ key: KeyHandoffSecret, for account: KeychainAccountMetadata) throws {
        defer { key.wipe() }
        let socket = try open(.handOverKey, account: account)
        try socket.writeKey(key)
        guard try socket.readHeader(expecting: .done, maximumLength: 0) == 0 else {
            throw KeyHandoffError.protocolViolation
        }
    }

    private func open(_ exchange: KeyHandoffExchange, account: KeychainAccountMetadata) throws -> KeyHandoffSocket {
        let socket = try KeyHandoffSocket.connect(to: socketPath)
        try verifier.verify(try socket.peerToken())
        try socket.sendHello(KeyHandoffHello(exchange: exchange, account: account))
        let reply = try socket.receiveHello()
        guard reply.exchange == exchange else {
            throw KeyHandoffError.protocolViolation
        }
        guard reply.account == account else {
            throw KeyHandoffError.accountMismatch
        }
        return socket
    }
}

public final class KeyHandoffListener: @unchecked Sendable {
    public let socketPath: String
    private let verifier: KeyHandoffPeerVerifier
    private let endpoint: any KeyHandoffEndpoint
    private let queue = DispatchQueue(label: "io.damao.realcoffee.key-handoff")
    private let lock = NSLock()
    private var source: (any DispatchSourceRead)?

    public init(socketPath: String, verifier: KeyHandoffPeerVerifier, endpoint: any KeyHandoffEndpoint) {
        self.socketPath = socketPath
        self.verifier = verifier
        self.endpoint = endpoint
    }

    deinit {
        stop()
    }

    public func start() throws {
        var address = try KeyHandoffSocket.address(for: socketPath)
        let descriptor = try KeyHandoffSocket.makeStream()
        unlink(socketPath)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0,
              chmod(socketPath, 0o600) == 0,
              listen(descriptor, 8) == 0,
              fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0
        else {
            let failure = errno
            close(descriptor)
            throw KeyHandoffError.socketFailure(errno: failure)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let path = socketPath
        source.setEventHandler { [weak self] in
            self?.acceptPending(on: descriptor)
        }
        source.setCancelHandler {
            close(descriptor)
            unlink(path)
        }
        lock.withLock { self.source = source }
        source.resume()
    }

    public func stop() {
        let current = lock.withLock { () -> (any DispatchSourceRead)? in
            let current = source
            source = nil
            return current
        }
        current?.cancel()
    }

    private func acceptPending(on listening: Int32) {
        while true {
            let accepted = accept(listening, nil, nil)
            guard accepted >= 0 else {
                return
            }
            _ = fcntl(accepted, F_SETFL, fcntl(accepted, F_GETFL) & ~O_NONBLOCK)
            let socket = KeyHandoffSocket(descriptor: accepted)
            try? serve(socket)
        }
    }

    private func serve(_ socket: borrowing KeyHandoffSocket) throws {
        try socket.configure()
        try verifier.verify(try socket.peerToken())
        let hello = try socket.receiveHello()
        guard let own = endpoint.currentAccount() else {
            throw KeyHandoffError.noAccount
        }
        guard hello.account == own else {
            throw KeyHandoffError.accountMismatch
        }
        try socket.sendHello(KeyHandoffHello(exchange: hello.exchange, account: own))
        switch hello.exchange {
        case .requestKey:
            let key = try endpoint.exportUserKey(for: own)
            defer { key.wipe() }
            try socket.writeKey(key)
        case .handOverKey:
            let key = try socket.readKey()
            defer { key.wipe() }
            try endpoint.importUserKey(key, for: own)
            try socket.writeFrame(.done, data: Data())
        }
    }
}
#endif
