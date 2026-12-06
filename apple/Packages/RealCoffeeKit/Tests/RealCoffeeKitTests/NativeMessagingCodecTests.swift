import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct NativeMessagingCodecTests {
    @Test
    func encodeAndDecodeFrameUsesNativeEndianLengthPrefix() throws {
        let payload = Data("{\"id\":\"1\",\"method\":\"ping\"}".utf8)
        let frame = try NativeMessagingCodec.encodeFrame(payload)

        #expect(frame.count == 4 + payload.count)
        var lengthPrefix: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &lengthPrefix) { frame.prefix(4).copyBytes(to: $0) }
        #expect(lengthPrefix == UInt32(payload.count))

        let decoded = try NativeMessagingCodec.decodeFrame(frame)
        #expect(decoded == payload)
    }

    @Test
    func pipeReadAndWriteSupportsMultipleFramesAndEof() async throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        let reader = pipe.fileHandleForReading

        let first = Data("{\"id\":\"1\",\"method\":\"ping\"}".utf8)
        let second = Data("{\"id\":2,\"method\":\"getStatus\"}".utf8)

        let writeTask = Task.detached {
            try NativeMessagingCodec.writeFrame(first, to: writer)
            try NativeMessagingCodec.writeFrame(second, to: writer)
            try writer.close()
        }

        let (readFirst, readSecond, readEof) = try await BlockingWork.run {
            (
                try NativeMessagingCodec.readFrame(from: reader),
                try NativeMessagingCodec.readFrame(from: reader),
                try NativeMessagingCodec.readFrame(from: reader)
            )
        }
        try await writeTask.value

        #expect(readFirst == first)
        #expect(readSecond == second)
        #expect(readEof == nil)
    }

    @Test
    func readFrameReassemblesChunkedPipeWrites() async throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        let reader = pipe.fileHandleForReading

        let payload = Data("{\"id\":\"chunk\",\"method\":\"sync\"}".utf8)
        let frame = try NativeMessagingCodec.encodeFrame(payload)
        let splitPoint = 2
        let secondSplit = 10

        let writeTask = Task.detached {
            try writer.write(contentsOf: frame.prefix(splitPoint))
            try await Task.sleep(for: .milliseconds(20))
            try writer.write(contentsOf: frame[splitPoint ..< secondSplit])
            try await Task.sleep(for: .milliseconds(20))
            try writer.write(contentsOf: frame[secondSplit...])
            try writer.close()
        }

        let (received, eof) = try await BlockingWork.run {
            (try NativeMessagingCodec.readFrame(from: reader), try NativeMessagingCodec.readFrame(from: reader))
        }
        try await writeTask.value

        #expect(received == payload)
        #expect(eof == nil)
    }

    @Test
    func truncatedHeaderAndPayloadThrowExpectedErrors() throws {
        #expect(throws: NativeMessagingCodecError.truncatedHeader) {
            _ = try NativeMessagingCodec.decodeFrame(Data([0x01, 0x00]))
        }

        var declaredLength: UInt32 = 16
        var partialFrame = withUnsafeBytes(of: &declaredLength) { Data($0) }
        partialFrame.append(Data("short".utf8))

        #expect(throws: NativeMessagingCodecError.truncatedPayload(expected: 16, actual: 5)) {
            _ = try NativeMessagingCodec.decodeFrame(partialFrame)
        }

        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: partialFrame)
        try pipe.fileHandleForWriting.close()

        #expect(throws: NativeMessagingCodecError.truncatedPayload(expected: 16, actual: 5)) {
            _ = try NativeMessagingCodec.readFrame(from: pipe.fileHandleForReading)
        }

        let headerPipe = Pipe()
        try headerPipe.fileHandleForWriting.write(contentsOf: Data([0x05, 0x00, 0x00]))
        try headerPipe.fileHandleForWriting.close()

        #expect(throws: NativeMessagingCodecError.truncatedHeader) {
            _ = try NativeMessagingCodec.readFrame(from: headerPipe.fileHandleForReading)
        }
    }

    @Test
    func rejectsFramesExceedingOneMiB() throws {
        let exactLimit = Data(repeating: 0x61, count: NativeMessagingCodec.maxFrameSize)
        let encodedExact = try NativeMessagingCodec.encodeFrame(exactLimit)
        #expect(try NativeMessagingCodec.decodeFrame(encodedExact) == exactLimit)

        let oversized = Data(repeating: 0x61, count: NativeMessagingCodec.maxFrameSize + 1)
        #expect(throws: NativeMessagingCodecError.frameTooLarge(
            size: NativeMessagingCodec.maxFrameSize + 1,
            maxSize: NativeMessagingCodec.maxFrameSize
        )) {
            _ = try NativeMessagingCodec.encodeFrame(oversized)
        }

        var hugeLength = UInt32(NativeMessagingCodec.maxFrameSize + 1)
        let hugeHeader = withUnsafeBytes(of: &hugeLength) { Data($0) }
        #expect(throws: NativeMessagingCodecError.frameTooLarge(
            size: NativeMessagingCodec.maxFrameSize + 1,
            maxSize: NativeMessagingCodec.maxFrameSize
        )) {
            _ = try NativeMessagingCodec.decodeFrame(hugeHeader)
        }

        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: hugeHeader)
        try pipe.fileHandleForWriting.close()
        #expect(throws: NativeMessagingCodecError.frameTooLarge(
            size: NativeMessagingCodec.maxFrameSize + 1,
            maxSize: NativeMessagingCodec.maxFrameSize
        )) {
            _ = try NativeMessagingCodec.readFrame(from: pipe.fileHandleForReading)
        }
    }
}
