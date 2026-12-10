import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct NativeMessagingUpdateFolderTests {
    @MainActor
    private func makeUnlockedDispatcher(
        items: [FfiVaultItem],
        folders: [FfiVaultFolder]
    ) async throws -> (dispatcher: NativeMessagingDispatcher, engine: MockVaultEngine, tempDir: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-nm-folder-tests-\(UUID().uuidString)", isDirectory: true)
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.nmfoldertests",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        biometrics.attach(to: keychainBackend)
        let engine = MockVaultEngine()
        engine.storedItems = items
        engine.storedFolders = folders
        let store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(
                service: environment.keychainService,
                accessGroup: nil,
                backend: keychainBackend
            ),
            biometricAuthenticator: biometrics,
            clipboardService: ClipboardService(clearTimeoutSeconds: 0),
            engine: engine,
            engineFactory: { _, _, _, _ in engine }
        )
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        return (NativeMessagingDispatcher(store: store), engine, tempDir)
    }

    private func filedLogin(id: String, folderId: String?) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: folderId,
            cipherType: .login,
            name: "Filed Login",
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: "alice",
                password: "FiledPassword!1",
                totp: nil,
                uris: [],
                passwordRevisionDate: nil,
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    @MainActor
    private func dispatchRaw(
        _ json: String,
        to dispatcher: NativeMessagingDispatcher
    ) async throws -> NativeVaultItemDetail {
        let request = try JSONDecoder().decode(NativeMessagingRequest.self, from: Data(json.utf8))
        let response = await dispatcher.dispatch(request)
        #expect(response.ok)
        return try response.decodeResult(NativeVaultItemDetail.self)
    }

    @Test
    @MainActor
    func updateItemKeepsMovesAndClearsTheFolderByPresenceOfFolderId() async throws {
        let harness = try await makeUnlockedDispatcher(
            items: [filedLogin(id: "filed-1", folderId: "folder-a")],
            folders: [
                FfiVaultFolder(id: "folder-a", name: "Work", creationDate: nil, revisionDate: nil),
                FfiVaultFolder(id: "folder-b", name: "Home", creationDate: nil, revisionDate: nil),
            ]
        )
        defer { try? FileManager.default.removeItem(at: harness.tempDir) }

        let omitted = try await dispatchRaw(
            #"{"id":"1","method":"updateItem","params":{"id":"filed-1","name":"Renamed"}}"#,
            to: harness.dispatcher
        )
        #expect(omitted.name == "Renamed")
        #expect(omitted.folderId == "folder-a")
        #expect(harness.engine.storedItems.first?.folderId == "folder-a")

        let moved = try await dispatchRaw(
            #"{"id":"2","method":"updateItem","params":{"id":"filed-1","folderId":"folder-b"}}"#,
            to: harness.dispatcher
        )
        #expect(moved.folderId == "folder-b")
        #expect(harness.engine.storedItems.first?.folderId == "folder-b")

        let cleared = try await dispatchRaw(
            #"{"id":"3","method":"updateItem","params":{"id":"filed-1","folderId":null}}"#,
            to: harness.dispatcher
        )
        #expect(cleared.folderId == nil)
        #expect(harness.engine.storedItems.first?.folderId == nil)
        #expect(harness.engine.storedItems.first?.name == "Renamed")

        let omittedAfterClear = try await dispatchRaw(
            #"{"id":"4","method":"updateItem","params":{"id":"filed-1","favorite":true}}"#,
            to: harness.dispatcher
        )
        #expect(omittedAfterClear.folderId == nil)
        #expect(omittedAfterClear.favorite)
    }
}
