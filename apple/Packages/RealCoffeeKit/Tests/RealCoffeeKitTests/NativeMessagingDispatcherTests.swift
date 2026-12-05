import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct NativeMessagingDispatcherTests {
    @MainActor
    private func makeHarness(
        engine: MockVaultEngine = MockVaultEngine(),
        biometrics: MockBiometricAuthenticator = MockBiometricAuthenticator(),
        keychainBackend: MockKeychainBackend = MockKeychainBackend()
    ) -> (
        store: VaultStore,
        dispatcher: NativeMessagingDispatcher,
        engine: MockVaultEngine,
        biometrics: MockBiometricAuthenticator,
        tempDir: URL
    ) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-nm-tests-\(UUID().uuidString)", isDirectory: true)
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.nmtests",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let keychain = KeychainStore(
            service: environment.keychainService,
            accessGroup: nil,
            backend: keychainBackend
        )
        biometrics.attach(to: keychainBackend)
        let store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: ClipboardService(clearTimeoutSeconds: 0),
            engine: engine,
            engineFactory: { _, _, _, _ in engine }
        )
        let dispatcher = NativeMessagingDispatcher(store: store)
        return (store, dispatcher, engine, biometrics, tempDir)
    }

    private func loginItem(
        id: String,
        name: String,
        username: String?,
        password: String?,
        totp: String? = nil,
        uri: String? = nil,
        favorite: Bool = false
    ) -> FfiVaultItem {
        let uris = uri.map { [FfiVaultLoginUri(uri: $0, matchType: nil)] } ?? []
        return FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: name,
            notes: nil,
            favorite: favorite,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: username,
                password: password,
                totp: totp,
                uris: uris,
                passwordRevisionDate: nil,
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    @Test
    @MainActor
    func statusBiometricUnlockFailureLockAndPasswordFallback() async throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.tempDir) }

        let signedOutPing = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "1", method: "ping")
        )
        #expect(signedOutPing.ok)
        let signedOutStatus = try signedOutPing.decodeResult(NativeVaultStatusResult.self)
        #expect(signedOutStatus.status == "signedOut")
        #expect(!signedOutStatus.canUnlockWithBiometrics)
        #expect(signedOutStatus.version == RealCoffeeCore.coreVersion())

        let lockedQueryWhenSignedOut = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "2",
                method: "listItemsForUri",
                params: .object(["uri": .string("https://github.com")])
            )
        )
        #expect(!lockedQueryWhenSignedOut.ok)
        #expect(lockedQueryWhenSignedOut.error?.code == .notSignedIn)

        harness.engine.storedItems = [
            loginItem(
                id: "gh-1",
                name: "GitHub",
                username: "alice",
                password: "gh-password",
                totp: "JBSWY3DPEHPK3PXP",
                uri: "https://github.com/login"
            ),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        let lockedStatusResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "3", method: "getStatus")
        )
        #expect(lockedStatusResp.ok)
        let lockedStatus = try lockedStatusResp.decodeResult(NativeVaultStatusResult.self)
        #expect(lockedStatus.status == "locked")
        #expect(lockedStatus.email == "alice@example.com")
        #expect(lockedStatus.baseUrl == "https://vault.example")
        #expect(lockedStatus.canUnlockWithBiometrics)

        harness.biometrics.nextResult = .failure(.failed("Touch ID did not recognize fingerprint"))
        let failedBioResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "4", method: "unlockWithBiometrics")
        )
        #expect(!failedBioResp.ok)
        #expect(failedBioResp.error?.code == .locked)
        #expect(harness.store.status == .locked)

        let listWhileLocked = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "5",
                method: "listItemsForUri",
                params: .object(["uri": .string("https://github.com")])
            )
        )
        #expect(!listWhileLocked.ok)
        #expect(listWhileLocked.error?.code == .locked)

        harness.biometrics.nextResult = .failure(.cancelled)
        let cancelledBioResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "6", method: "unlockWithBiometrics")
        )
        #expect(!cancelledBioResp.ok)
        #expect(cancelledBioResp.error?.code == .biometricsCancelled)

        harness.biometrics.nextResult = .success(())
        let bioUnlockResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "7", method: "unlockWithBiometrics")
        )
        #expect(bioUnlockResp.ok)
        let unlockedStatus = try bioUnlockResp.decodeResult(NativeVaultStatusResult.self)
        #expect(unlockedStatus.status == "unlocked")

        let lockResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "8", method: "lock")
        )
        #expect(lockResp.ok)
        #expect(harness.store.status == .locked)

        let passwordUnlockResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "9",
                method: "unlockWithPassword",
                params: .object(["masterPassword": .string("MasterPassword!2026")])
            )
        )
        #expect(passwordUnlockResp.ok)
        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func uriMatchingSearchGetItemTotpCrudAndGenerators() async throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.tempDir) }

        harness.engine.storedItems = [
            loginItem(
                id: "item-gh",
                name: "GitHub Work",
                username: "alice-work",
                password: "work-password-1",
                totp: "JBSWY3DPEHPK3PXP",
                uri: "https://github.com/login",
                favorite: true
            ),
            loginItem(
                id: "item-gl",
                name: "GitLab",
                username: "alice-gl",
                password: "gl-password-1",
                uri: "https://gitlab.com/users/sign_in"
            ),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let syncResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: 10, method: "sync")
        )
        #expect(syncResp.ok)
        let syncResult = try syncResp.decodeResult(NativeSyncResult.self)
        #expect(syncResult.ciphers == 2)

        let uriResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "11",
                method: "listItemsForUri",
                params: .object(["uri": .string("https://gist.github.com/settings")])
            )
        )
        #expect(uriResp.ok)
        let uriItems = try uriResp.decodeResult(NativeItemListResult.self)
        #expect(uriItems.items.map(\.id) == ["item-gh"])
        #expect(uriItems.items.first?.hasTotp == true)

        let searchResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "12",
                method: "searchItems",
                params: .object(["query": .string("gitlab")])
            )
        )
        #expect(searchResp.ok)
        let searchItems = try searchResp.decodeResult(NativeItemListResult.self)
        #expect(searchItems.items.map(\.id) == ["item-gl"])

        let getResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "13",
                method: "getItem",
                params: .object(["id": .string("item-gh")])
            )
        )
        #expect(getResp.ok)
        let detail = try getResp.decodeResult(NativeVaultItemDetail.self)
        #expect(detail.login?.password == "work-password-1")
        #expect(detail.totpCode?.code.count == 6)

        let totpByItemResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "14",
                method: "generateTotp",
                params: .object([
                    "itemId": .string("item-gh"),
                    "timestampSecs": .int(59),
                ])
            )
        )
        #expect(totpByItemResp.ok)
        let totpByItem = try totpByItemResp.decodeResult(NativeTotpResult.self)
        #expect(totpByItem.code == "996554")

        let totpRawResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "15",
                method: "generateTotp",
                params: .object([
                    "secret": .string("JBSWY3DPEHPK3PXP"),
                    "timestampSecs": .int(59),
                ])
            )
        )
        #expect(totpRawResp.ok)
        let totpRaw = try totpRawResp.decodeResult(NativeTotpResult.self)
        #expect(totpRaw.code == "996554")

        let createResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "16",
                method: "createItem",
                params: .object([
                    "name": .string("Example Site"),
                    "cipherType": .string("login"),
                    "login": .object([
                        "username": .string("bob@example.com"),
                        "password": .string("BobSecret!99"),
                        "uris": .array([
                            .object(["uri": .string("https://example.org/login")]),
                        ]),
                    ]),
                ])
            )
        )
        #expect(createResp.ok)
        let created = try createResp.decodeResult(NativeVaultItemDetail.self)
        #expect(created.name == "Example Site")
        #expect(created.login?.username == "bob@example.com")

        let updateResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "17",
                method: "updateItem",
                params: .object([
                    "id": .string(created.id),
                    "name": .string("Example Site Updated"),
                    "login": .object([
                        "username": .string("bob@example.com"),
                        "password": .string("BobRotated!100"),
                        "uris": .array([
                            .object(["uri": .string("https://example.org/login")]),
                        ]),
                    ]),
                ])
            )
        )
        #expect(updateResp.ok)
        let updated = try updateResp.decodeResult(NativeVaultItemDetail.self)
        #expect(updated.name == "Example Site Updated")
        #expect(updated.login?.password == "BobRotated!100")

        let genPwdResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "18",
                method: "generatePassword",
                params: .object([
                    "length": .int(24),
                    "symbols": .bool(false),
                ])
            )
        )
        #expect(genPwdResp.ok)
        let generatedPwd = try genPwdResp.decodeResult(NativePasswordGenerationResult.self)
        #expect(generatedPwd.password.count == 24)

        let genPhraseResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "19",
                method: "generatePassphrase",
                params: .object([
                    "wordCount": .int(5),
                    "separator": .string("_"),
                ])
            )
        )
        #expect(genPhraseResp.ok)
        let generatedPhrase = try genPhraseResp.decodeResult(NativePassphraseGenerationResult.self)
        #expect(generatedPhrase.passphrase.split(separator: "_").count == 5)
    }

    @Test
    @MainActor
    func redactsSecretsFromErrorResponses() async throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.tempDir) }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        let wrongSecret = "SuperSecretMasterPassword#42"
        let badPasswordResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "20",
                method: "unlockWithPassword",
                params: .object(["masterPassword": .string(wrongSecret)])
            )
        )
        #expect(!badPasswordResp.ok)
        let badPasswordMsg = badPasswordResp.error?.message ?? ""
        #expect(!badPasswordMsg.contains(wrongSecret))

        let rawTotpSecret = "JBSWY3DPEHPK3PXP_INVALID!"
        let badTotpResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "21",
                method: "generateTotp",
                params: .object(["secret": .string(rawTotpSecret)])
            )
        )
        #expect(!badTotpResp.ok)
        let badTotpMsg = badTotpResp.error?.message ?? ""
        #expect(!badTotpMsg.contains(rawTotpSecret))

        let redacted = NativeMessagingErrorRedactor.redact(
            "Auth failed with Bearer eyJhbGciOiJIUzI1NiJ9.secret and refresh_token=tok123 userKey=uk999",
            extraSecrets: ["extra-secret-value"]
        )
        #expect(!redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!redacted.contains("tok123"))
        #expect(!redacted.contains("uk999"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test
    @MainActor
    func handlesMalformedJsonUnknownMethodNotFoundAndUnavailableBiometrics() async throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.tempDir) }

        let malformedResponseData = await harness.dispatcher.dispatch(
            requestData: Data("{\"id\":\"bad-1\",\"method\":123}".utf8)
        )
        let malformedResponse = try JSONDecoder().decode(NativeMessagingResponse.self, from: malformedResponseData)
        #expect(!malformedResponse.ok)
        #expect(malformedResponse.id == .string("bad-1"))
        #expect(malformedResponse.error?.code == .invalidRequest)

        let unknownMethod = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "unk-1", method: "nonExistentMethod")
        )
        #expect(!unknownMethod.ok)
        #expect(unknownMethod.error?.code == .invalidRequest)

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let missingItem = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "nf-1",
                method: "getItem",
                params: .object(["id": .string("does-not-exist")])
            )
        )
        #expect(!missingItem.ok)
        #expect(missingItem.error?.code == .notFound)

        try await harness.store.lock()
        harness.biometrics.nextResult = .failure(.unavailable("Touch ID hardware unavailable"))
        let unavailableBio = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "bio-unavail", method: "unlockWithBiometrics")
        )
        #expect(!unavailableBio.ok)
        #expect(unavailableBio.error?.code == .biometricsUnavailable)

        let wrongPassword = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "auth-fail",
                method: "unlockWithPassword",
                params: .object(["masterPassword": .string("wrong")])
            )
        )
        #expect(!wrongPassword.ok)
        #expect(wrongPassword.error?.code == .authFailed)
    }

    @Test
    @MainActor
    func passkeyListCreateAssertAndTouchIdUnlock() async throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.tempDir) }

        let signedOutList = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-out",
                method: "passkey_list",
                params: .object(["rpId": .string("example.com")])
            )
        )
        #expect(!signedOutList.ok)
        #expect(signedOutList.error?.code == .notSignedIn)

        harness.engine.storedItems = [
            loginItem(
                id: "existing-login",
                name: "Example Login",
                username: "existing@example.com",
                password: "existing-password",
                uri: "https://example.com"
            ),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        let lockedCreate = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-locked",
                method: "passkey_create",
                params: .object([
                    "rpId": .string("example.com"),
                    "userHandle": .string("dXNlci0x"),
                    "userName": .string("alice@example.com"),
                    "challenge": .string("Y2hhbGxlbmdl"),
                    "origin": .string("https://example.com"),
                ])
            )
        )
        #expect(!lockedCreate.ok)
        #expect(lockedCreate.error?.code == .locked)

        harness.biometrics.nextResult = .success(())
        let bioUnlock = await harness.dispatcher.dispatch(
            NativeMessagingRequest(id: "pk-bio", method: "unlockWithBiometrics")
        )
        #expect(bioUnlock.ok)

        let createNewResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-create-new",
                method: "passkey_create",
                params: .object([
                    "rpId": .string("example.com"),
                    "rpName": .string("Example Corp"),
                    "userHandle": .string("dXNlci1oYW5kbGUtMQ"),
                    "userName": .string("alice@example.com"),
                    "userDisplayName": .string("Alice"),
                    "challenge": .string("cmVnLWNoYWxsZW5nZS0x"),
                    "origin": .string("https://login.example.com"),
                    "pubKeyCredParams": .array([.int(-7)]),
                    "discoverable": .bool(true),
                    "userVerified": .bool(true),
                    "itemName": .string("Example Passkey Item"),
                ])
            )
        )
        #expect(createNewResp.ok)
        let created = try createNewResp.decodeResult(NativePasskeyCreateResult.self)
        #expect(created.itemName == "Example Passkey Item")
        #expect(created.id == created.rawId)
        #expect(created.algorithm == -7)
        #expect(created.transports == ["internal"])
        #expect(!created.attestationObject.isEmpty)
        #expect(!created.publicKeySpki.isEmpty)

        let excludeConflictResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-create-conflict",
                method: "passkey_create",
                params: .object([
                    "rpId": .string("example.com"),
                    "userHandle": .string("dXNlci1oYW5kbGUtMQ"),
                    "userName": .string("alice@example.com"),
                    "challenge": .string("cmVnLWNoYWxsZW5nZS0y"),
                    "origin": .string("https://example.com"),
                    "excludeCredentialIds": .array([.string(created.rawId)]),
                ])
            )
        )
        #expect(!excludeConflictResp.ok)
        #expect(excludeConflictResp.error?.code == .conflict)

        let attachResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-attach",
                method: "passkey_create",
                params: .object([
                    "rpId": .string("example.org"),
                    "rpName": .string("Org App"),
                    "userHandle": .string("dXNlci1oYW5kbGUtMg"),
                    "userName": .string("existing@example.com"),
                    "challenge": .string("cmVnLWNoYWxsZW5nZS0z"),
                    "origin": .string("https://example.org"),
                    "pubKeyCredParams": .array([.int(-8)]),
                    "targetItemId": .string("existing-login"),
                ])
            )
        )
        #expect(attachResp.ok)
        let attached = try attachResp.decodeResult(NativePasskeyCreateResult.self)
        #expect(attached.itemId == "existing-login")
        #expect(attached.algorithm == -8)
        let existingAfterAttach = harness.store.items.first(where: { $0.id == "existing-login" })
        #expect(existingAfterAttach?.login?.password == "existing-password")
        #expect(existingAfterAttach?.login?.fido2Credentials.count == 1)

        let listResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-list",
                method: "passkey_list",
                params: .object(["rpId": .string("example.com")])
            )
        )
        #expect(listResp.ok)
        let listed = try listResp.decodeResult(NativePasskeyListResult.self)
        #expect(listed.passkeys.count == 1)
        let listedPasskey = try #require(listed.passkeys.first)
        #expect(listedPasskey.credentialId == created.rawId)
        #expect(listedPasskey.userName == "alice@example.com")

        let subdomainResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-list-subdomain",
                method: "passkey_list",
                params: .object(["rpId": .string("app.example.com")])
            )
        )
        #expect(subdomainResp.ok)
        #expect(try subdomainResp.decodeResult(NativePasskeyListResult.self).passkeys.isEmpty)
        let encodedListJson = String(data: try JSONEncoder().encode(listResp), encoding: .utf8) ?? ""
        let storedKeyValue = harness.store.items
            .first(where: { $0.id == created.itemId })?
            .login?.fido2Credentials.first?.keyValue ?? ""
        #expect(!storedKeyValue.isEmpty)
        #expect(!encodedListJson.contains(storedKeyValue))

        let filteredOutList = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-list-filtered",
                method: "passkey_list",
                params: .object([
                    "rpId": .string("example.com"),
                    "allowCredentialIds": .array([.string("AAAAAAAAAAAAAAAAAAAAAA")]),
                ])
            )
        )
        #expect(filteredOutList.ok)
        let emptyList = try filteredOutList.decodeResult(NativePasskeyListResult.self)
        #expect(emptyList.passkeys.isEmpty)

        if var createdItem = harness.engine.storedItems.first(where: { $0.id == created.itemId }) {
            createdItem.login?.fido2Credentials[0].counter = "4"
            _ = try harness.engine.updateItem(item: createdItem)
            _ = try await harness.store.sync()
        }

        let assertResp = await harness.dispatcher.dispatch(
            NativeMessagingRequest(
                id: "pk-assert",
                method: "passkey_assert",
                params: .object([
                    "itemId": .string(created.itemId),
                    "credentialId": .string(created.rawId),
                    "rpId": .string("example.com"),
                    "challenge": .string("YXNzZXJ0LWNoYWxsZW5nZS0x"),
                    "origin": .string("https://app.example.com"),
                    "userVerified": .bool(true),
                ])
            )
        )
        #expect(assertResp.ok)
        let asserted = try assertResp.decodeResult(NativePasskeyAssertResult.self)
        #expect(asserted.itemId == created.itemId)
        #expect(asserted.id == created.rawId)
        #expect(asserted.counterUpdated == true)
        #expect(!asserted.signature.isEmpty)
        #expect(asserted.userHandle == "dXNlci1oYW5kbGUtMQ")

        let storedAfterAssert = harness.store.items.first(where: { $0.id == created.itemId })
        #expect(storedAfterAssert?.login?.fido2Credentials.first?.counter == "5")
        #expect((harness.store.frecency[created.itemId]?.useCount ?? 0) >= 1)
    }
}
