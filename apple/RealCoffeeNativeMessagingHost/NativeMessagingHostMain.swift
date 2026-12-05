import Foundation
import RealCoffeeKit

@main
struct NativeMessagingHostMain {
    static func main() async {
        guard NativeMessagingHostServer.admit(
            arguments: CommandLine.arguments,
            verifier: ManifestNativeMessagingCallerVerifier(),
            output: FileHandle.standardOutput
        ) else {
            exit(1)
        }

        let dispatcher: NativeMessagingDispatcher
        do {
            let store = try await MainActor.run {
                try VaultStore.live()
            }
            try? await store.bootstrap()
            dispatcher = await MainActor.run {
                NativeMessagingDispatcher(store: store)
            }
        } catch {
            await drainWithStartupError()
            return
        }

        await NativeMessagingHostServer.serve(
            dispatcher: dispatcher,
            input: FileHandle.standardInput,
            output: FileHandle.standardOutput
        )
    }

    private static func readNextFrame() async throws -> Data? {
        try await Task.detached(priority: .userInitiated) {
            try NativeMessagingCodec.readFrame(from: FileHandle.standardInput)
        }.value
    }

    private static func drainWithStartupError() async {
        let encoder = JSONEncoder()
        while true {
            let requestData: Data?
            do {
                requestData = try await readNextFrame()
            } catch {
                let code = NativeMessagingHostServer.errorCode(for: error)
                try? NativeMessagingCodec.writeFrame(
                    NativeMessagingHostServer.errorFrame(code),
                    to: FileHandle.standardOutput
                )
                break
            }
            guard requestData != nil else {
                break
            }
            let response = NativeMessagingResponse.failure(
                id: nil,
                code: .internalError,
                message: "Failed to initialize vault environment."
            )
            if let encoded = try? encoder.encode(response) {
                try? NativeMessagingCodec.writeFrame(encoded, to: FileHandle.standardOutput)
            }
        }
    }
}
