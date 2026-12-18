import Foundation

public enum NativeMessagingHostErrorCode: String, Sendable, Equatable {
    case callerRejected
    case frameTooLarge
    case malformedFrame
}

public enum NativeMessagingHostServer {
    public static func errorFrame(_ code: NativeMessagingHostErrorCode) -> Data {
        Data("{\"ok\":false,\"error\":\"\(code.rawValue)\"}".utf8)
    }

    public static func callerOrigin(in arguments: [String]) -> String? {
        arguments.count > 1 ? arguments[1] : nil
    }

    public static func admit(
        arguments: [String],
        verifier: any NativeMessagingCallerVerifier,
        output: FileHandle
    ) -> Bool {
        let callerOrigin = callerOrigin(in: arguments)
        do {
            try verifier.verify(callerOrigin: callerOrigin)
            return true
        } catch {
            try? NativeMessagingCodec.writeFrame(errorFrame(.callerRejected), to: output)
            return false
        }
    }

    public static func errorCode(for error: Error) -> NativeMessagingHostErrorCode {
        if let codecError = error as? NativeMessagingCodecError,
           case .frameTooLarge = codecError {
            return .frameTooLarge
        }
        return .malformedFrame
    }

    @MainActor
    public static func run(
        store: VaultStore,
        dispatcher: NativeMessagingDispatcher,
        input: FileHandle,
        output: FileHandle,
        lockEvents: (any NativeMessagingLockEventSource)?,
        terminationSignal: Int32? = SIGTERM
    ) async {
        let (inputs, continuation) = AsyncStream.makeStream(of: NativeMessagingHostInput.self)
        let writer = NativeMessagingFrameWriter(output: output) {
            continuation.yield(.endOfInput)
        }
        let session = NativeMessagingSession(
            store: store,
            dispatcher: dispatcher,
            writer: writer,
            lockEvents: lockEvents
        )
        let termination = terminationSignal.map { forwardTermination(signal: $0, to: continuation) }
        startReading(input, into: continuation)
        await session.run(inputs)
        termination?.cancel()
    }

    private static func startReading(
        _ input: FileHandle,
        into continuation: AsyncStream<NativeMessagingHostInput>.Continuation
    ) {
        let reader = Thread {
            while true {
                do {
                    guard let frame = try NativeMessagingCodec.readFrame(from: input) else {
                        continuation.yield(.endOfInput)
                        return
                    }
                    continuation.yield(.frame(frame))
                } catch {
                    continuation.yield(.malformedFrame(errorCode(for: error)))
                    return
                }
            }
        }
        reader.start()
    }

    private static func forwardTermination(
        signal signalNumber: Int32,
        to continuation: AsyncStream<NativeMessagingHostInput>.Continuation
    ) -> any DispatchSourceSignal {
        signal(signalNumber, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
        source.setEventHandler {
            continuation.yield(.terminate)
        }
        source.resume()
        return source
    }
}
