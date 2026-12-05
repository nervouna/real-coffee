import Foundation
import RealCoffeeKit

@main
struct NativeMessagingHostMain {
    static func main() async {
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

        while true {
            let requestData: Data?
            do {
                requestData = try await readNextFrame()
            } catch {
                break
            }

            guard let requestData else {
                break
            }

            let responseData = await dispatcher.dispatch(requestData: requestData)
            do {
                try NativeMessagingCodec.writeFrame(responseData, to: FileHandle.standardOutput)
            } catch {
                break
            }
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
