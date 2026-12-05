import Foundation

public enum NativeMessagingCodecError: Error, Sendable, Equatable {
    case truncatedHeader
    case truncatedPayload(expected: Int, actual: Int)
    case frameTooLarge(size: Int, maxSize: Int)
}

public enum NativeMessagingCodec {
    public static let maxFrameSize = 1_048_576

    public static func encodeFrame(_ payload: Data) throws -> Data {
        guard payload.count <= maxFrameSize else {
            throw NativeMessagingCodecError.frameTooLarge(size: payload.count, maxSize: maxFrameSize)
        }
        var length = UInt32(payload.count)
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(payload)
        return frame
    }

    public static func decodeFrame(_ data: Data) throws -> Data {
        guard data.count >= 4 else {
            throw NativeMessagingCodecError.truncatedHeader
        }
        var length: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &length) { data.prefix(4).copyBytes(to: $0) }
        let payloadLength = Int(length)
        guard payloadLength <= maxFrameSize else {
            throw NativeMessagingCodecError.frameTooLarge(size: payloadLength, maxSize: maxFrameSize)
        }
        let available = data.count - 4
        guard available >= payloadLength else {
            throw NativeMessagingCodecError.truncatedPayload(expected: payloadLength, actual: available)
        }
        return Data(data[4 ..< (4 + payloadLength)])
    }

    public static func readFrame(from handle: FileHandle) throws -> Data? {
        let header = try readExact(count: 4, from: handle)
        if header.isEmpty {
            return nil
        }
        guard header.count == 4 else {
            throw NativeMessagingCodecError.truncatedHeader
        }
        var length: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &length) { header.copyBytes(to: $0) }
        let payloadLength = Int(length)
        guard payloadLength <= maxFrameSize else {
            throw NativeMessagingCodecError.frameTooLarge(size: payloadLength, maxSize: maxFrameSize)
        }
        if payloadLength == 0 {
            return Data()
        }
        let payload = try readExact(count: payloadLength, from: handle)
        guard payload.count == payloadLength else {
            throw NativeMessagingCodecError.truncatedPayload(expected: payloadLength, actual: payload.count)
        }
        return payload
    }

    public static func writeFrame(_ payload: Data, to handle: FileHandle) throws {
        let frame = try encodeFrame(payload)
        try handle.write(contentsOf: frame)
    }

    public static func readMessage<T: Decodable>(
        _ type: T.Type,
        from handle: FileHandle,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T? {
        guard let payload = try readFrame(from: handle) else {
            return nil
        }
        return try decoder.decode(type, from: payload)
    }

    public static func writeMessage<T: Encodable>(
        _ value: T,
        to handle: FileHandle,
        encoder: JSONEncoder = JSONEncoder()
    ) throws {
        let payload = try encoder.encode(value)
        try writeFrame(payload, to: handle)
    }

    private static func readExact(count: Int, from handle: FileHandle) throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            guard let chunk = try handle.read(upToCount: count - buffer.count), !chunk.isEmpty else {
                break
            }
            buffer.append(chunk)
        }
        return buffer
    }
}
