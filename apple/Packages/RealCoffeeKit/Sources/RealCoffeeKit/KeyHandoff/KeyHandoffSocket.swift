#if os(macOS)
import Darwin
import Foundation

public enum KeyHandoffError: Error, Sendable, Equatable {
    case socketPathTooLong
    case socketFailure(errno: Int32)
    case peerRejected
    case noAccount
    case accountMismatch
    case refused
    case protocolViolation
}

enum KeyHandoffFrameType: UInt8 {
    case hello = 1
    case key = 2
    case done = 3
}

struct KeyHandoffSocket: ~Copyable {
    static let timeoutSeconds = 5
    static let maximumHelloLength = 16 * 1024
    static let maximumKeyLength = 1024

    let descriptor: Int32

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        Darwin.close(descriptor)
    }

    static func address(for path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else {
            throw KeyHandoffError.socketPathTooLong
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    static func makeStream() throws -> Int32 {
        try closingOnExec(Darwin.socket(AF_UNIX, SOCK_STREAM, 0))
    }

    static func accept(on listening: Int32) throws -> KeyHandoffSocket {
        KeyHandoffSocket(descriptor: try closingOnExec(Darwin.accept(listening, nil, nil)))
    }

    private static func closingOnExec(_ descriptor: Int32) throws -> Int32 {
        guard descriptor >= 0 else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            let failure = errno
            Darwin.close(descriptor)
            throw KeyHandoffError.socketFailure(errno: failure)
        }
        return descriptor
    }

    static func connect(to path: String) throws -> KeyHandoffSocket {
        var address = try address(for: path)
        let socket = KeyHandoffSocket(descriptor: try makeStream())
        try socket.configure()
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                Darwin.connect(socket.descriptor, generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
        return socket
    }

    func configure() throws {
        var one: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
        var timeout = timeval(tv_sec: Self.timeoutSeconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0
        else {
            throw KeyHandoffError.socketFailure(errno: errno)
        }
    }

    func peerToken() throws -> audit_token_t {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == socklen_t(MemoryLayout<audit_token_t>.size)
        else {
            throw KeyHandoffError.peerRejected
        }
        return token
    }

    func writeFrame(_ type: KeyHandoffFrameType, payload: UnsafeRawBufferPointer) throws {
        let length = UInt32(payload.count).bigEndian
        var header = [type.rawValue]
        withUnsafeBytes(of: length) { header.append(contentsOf: $0) }
        try header.withUnsafeBytes { try writeAll($0) }
        try writeAll(payload)
    }

    func writeFrame(_ type: KeyHandoffFrameType, data: Data) throws {
        try data.withUnsafeBytes { try writeFrame(type, payload: $0) }
    }

    func writeKey(_ secret: KeyHandoffSecret) throws {
        try secret.withUnsafeBytes { try writeFrame(.key, payload: $0) }
    }

    func readHeader(expecting type: KeyHandoffFrameType, maximumLength: Int) throws -> Int {
        var header = [UInt8](repeating: 0, count: 5)
        try header.withUnsafeMutableBytes { try readAll(into: $0) }
        guard header[0] == type.rawValue else {
            throw KeyHandoffError.protocolViolation
        }
        let length = header[1...4].reduce(0) { ($0 << 8) | Int($1) }
        guard length <= maximumLength else {
            throw KeyHandoffError.protocolViolation
        }
        return length
    }

    func readData(expecting type: KeyHandoffFrameType) throws -> Data {
        let length = try readHeader(expecting: type, maximumLength: Self.maximumHelloLength)
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { try readAll(into: $0) }
        return data
    }

    func readKey() throws -> KeyHandoffSecret {
        let length = try readHeader(expecting: .key, maximumLength: Self.maximumKeyLength)
        guard length > 0 else {
            throw KeyHandoffError.protocolViolation
        }
        let secret = KeyHandoffSecret(count: length)
        do {
            try secret.withUnsafeMutableBytes { try readAll(into: $0) }
        } catch {
            secret.wipe()
            throw error
        }
        return secret
    }

    private func writeAll(_ buffer: UnsafeRawBufferPointer) throws {
        guard var cursor = buffer.baseAddress else {
            return
        }
        var remaining = buffer.count
        while remaining > 0 {
            let written = Darwin.write(descriptor, cursor, remaining)
            if written < 0 {
                if errno == EINTR {
                    continue
                }
                throw KeyHandoffError.socketFailure(errno: errno)
            }
            cursor += written
            remaining -= written
        }
    }

    private func readAll(into buffer: UnsafeMutableRawBufferPointer) throws {
        guard var cursor = buffer.baseAddress else {
            return
        }
        var remaining = buffer.count
        while remaining > 0 {
            let count = Darwin.read(descriptor, cursor, remaining)
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                throw KeyHandoffError.socketFailure(errno: errno)
            }
            if count == 0 {
                throw KeyHandoffError.refused
            }
            cursor += count
            remaining -= count
        }
    }
}
#endif
