import Foundation
import RealCoffeeKit

@main
struct NativeMessagingHostMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        guard NativeMessagingHostServer.admit(
            arguments: CommandLine.arguments,
            verifier: ManifestNativeMessagingCallerVerifier(),
            output: FileHandle.standardOutput
        ) else {
            exit(1)
        }

        let store: VaultStore
        let dispatcher: NativeMessagingDispatcher
        do {
            store = try await MainActor.run {
                try VaultStore.live()
            }
            try? await store.bootstrap()
            dispatcher = await MainActor.run {
                makeDispatcher(store: store)
            }
        } catch {
            await drainWithStartupError()
            return
        }

        let lockEvents = await MainActor.run {
            SystemLockEventSource()
        }
        await NativeMessagingHostServer.run(
            store: store,
            dispatcher: dispatcher,
            input: FileHandle.standardInput,
            output: FileHandle.standardOutput,
            lockEvents: lockEvents
        )
    }

    @MainActor
    private static func makeDispatcher(store: VaultStore) -> NativeMessagingDispatcher {
        guard let link = KeyHandoffHostLink.live(store: store) else {
            return NativeMessagingDispatcher(store: store)
        }
        link.start()
        return NativeMessagingDispatcher(store: store) {
            await link.unlockFromApp()
        }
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
            guard let requestData else {
                break
            }
            let response = NativeMessagingResponse.failure(
                id: NativeMessagingDispatcher.requestId(in: requestData),
                code: .internalError,
                message: "Failed to initialize vault environment."
            )
            if let encoded = try? encoder.encode(response) {
                try? NativeMessagingCodec.writeFrame(encoded, to: FileHandle.standardOutput)
            }
        }
    }
}
