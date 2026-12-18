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
    private struct Binding {
        let source: any DispatchSourceRead
        let device: dev_t
        let inode: ino_t
    }

    private static let bindings = NSLock()

    public let socketPath: String
    private let verifier: KeyHandoffPeerVerifier
    private let endpoint: any KeyHandoffEndpoint
    private let queue = DispatchQueue(label: "io.damao.realcoffee.key-handoff")
    private var binding: Binding?

    public init(socketPath: String, verifier: KeyHandoffPeerVerifier, endpoint: any KeyHandoffEndpoint) {
        self.socketPath = socketPath
        self.verifier = verifier
        self.endpoint = endpoint
    }

    deinit {
        stop()
    }

    public func start() throws {
        let address = try KeyHandoffSocket.address(for: socketPath)
        try Self.bindings.withLock {
            relinquish()
            binding = try bind(address)
        }
    }

    public func stop() {
        Self.bindings.withLock { relinquish() }
    }

    private func relinquish() {
        guard let current = binding else {
            return
        }
        binding = nil
        removeSocketFile(device: current.device, inode: current.inode)
        current.source.cancel()
    }

    private func removeSocketFile(device: dev_t, inode: ino_t) {
        var info = stat()
        guard lstat(socketPath, &info) == 0, info.st_dev == device, info.st_ino == inode else {
            return
        }
        unlink(socketPath)
    }

    private func bind(_ address: sockaddr_un) throws -> Binding {
        var address = address
        let descriptor = try KeyHandoffSocket.makeStream()
        unlink(socketPath)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                Darwin.bind(descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        var info = stat()
        let identified = bound == 0 && lstat(socketPath, &info) == 0
        guard identified,
              chmod(socketPath, 0o600) == 0,
              listen(descriptor, 8) == 0,
              fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0
        else {
            let failure = errno
            if identified {
                removeSocketFile(device: info.st_dev, inode: info.st_ino)
            }
            close(descriptor)
            throw KeyHandoffError.socketFailure(errno: failure)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPending(on: descriptor)
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        return Binding(source: source, device: info.st_dev, inode: info.st_ino)
    }

    private func acceptPending(on listening: Int32) {
        while true {
            let socket: KeyHandoffSocket
            do {
                socket = try KeyHandoffSocket.accept(on: listening)
            } catch {
                return
            }
            _ = fcntl(socket.descriptor, F_SETFL, fcntl(socket.descriptor, F_GETFL) & ~O_NONBLOCK)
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
            try importKey(from: socket, for: own)
            try socket.writeFrame(.done, data: Data())
        }
    }

    private func importKey(from socket: borrowing KeyHandoffSocket, for own: KeychainAccountMetadata) throws {
        let key = try socket.readKey()
        defer { key.wipe() }
        try endpoint.importUserKey(key, for: own)
    }
}
#endif
