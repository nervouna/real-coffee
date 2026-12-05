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

    public static func admit(
        arguments: [String],
        verifier: any NativeMessagingCallerVerifier,
        output: FileHandle
    ) -> Bool {
        let callerOrigin = arguments.count > 1 ? arguments[1] : nil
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

    public static func serve(
        dispatcher: NativeMessagingDispatcher,
        input: FileHandle,
        output: FileHandle
    ) async {
        while true {
            let requestData: Data?
            do {
                requestData = try await Task.detached(priority: .userInitiated) {
                    try NativeMessagingCodec.readFrame(from: input)
                }.value
            } catch {
                try? NativeMessagingCodec.writeFrame(errorFrame(errorCode(for: error)), to: output)
                return
            }
            guard let requestData else {
                return
            }
            let responseData = await dispatcher.dispatch(requestData: requestData)
            do {
                try NativeMessagingCodec.writeFrame(responseData, to: output)
            } catch {
                return
            }
        }
    }
}
