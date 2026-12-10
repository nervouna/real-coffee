import Foundation
import Testing
@testable import RealCoffeeKit

@MainActor
final class RepromptHost {
    static let masterPassword = "MasterPassword!2026"
    static let wrongPassword = "WrongMasterPassword9"
    static let password = "RepromptCanaryPassword7Q2"
    static let totpSeed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    static let note = "RepromptCanaryNote9K4"
    static let hidden = "RepromptCanaryHidden3M8"
    static let cardNumber = "4000056655665556"
    static let cardCode = "9182"
    static let ssn = "RepromptCanarySsn5T1"
    static let plainPassword = "PlainCanaryPassword4H6"
    static let summaryAllowlist: Set<String> = [
        "id", "name", "cipherType", "folderId", "favorite", "reprompt", "username", "uris",
        "hasTotp", "score", "domainMatched", "matchedFields", "requiresReprompt",
    ]

    let engine = MockVaultEngine()
    let biometrics = MockBiometricAuthenticator()
    let keychainBackend = MockKeychainBackend()
    let tempDir: URL
    let store: VaultStore
    let dispatcher: NativeMessagingDispatcher
    private var requestCount = 0

    init(items: [FfiVaultItem]? = nil) async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-reprompt-\(UUID().uuidString)", isDirectory: true)
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.reprompttests",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let keychain = KeychainStore(service: environment.keychainService, accessGroup: nil, backend: keychainBackend)
        biometrics.attach(to: keychainBackend)
        let engine = self.engine
        engine.storedItems = items ?? [Self.repromptItem(), Self.plainItem()]
        store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: ClipboardService(clearTimeoutSeconds: 0),
            engine: engine,
            engineFactory: { _, _, _, _ in engine }
        )
        dispatcher = NativeMessagingDispatcher(store: store)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: Self.masterPassword
        )
        await store.settleBiometricKeyOperations()
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
    }

    static func repromptItem(id: String = "rp-1") -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: "folder-1",
            cipherType: .login,
            name: "Reprompt Bank",
            notes: note,
            favorite: true,
            reprompt: 1,
            fields: [
                FfiVaultField(name: "PIN", fieldType: .hidden, value: hidden, linkedId: nil),
                FfiVaultField(name: "Label", fieldType: .text, value: "public-label", linkedId: nil),
            ],
            login: FfiVaultLogin(
                username: "alice-rp",
                password: password,
                totp: totpSeed,
                uris: [FfiVaultLoginUri(uri: "https://bank.example.com/login", matchType: nil)],
                passwordRevisionDate: nil,
                fido2Credentials: []
            ),
            secureNote: nil,
            card: FfiVaultCard(
                cardholderName: "Alice",
                brand: "Visa",
                number: cardNumber,
                expMonth: "12",
                expYear: "2030",
                code: cardCode
            ),
            identity: FfiVaultIdentity(
                title: nil,
                firstName: "Alice",
                middleName: nil,
                lastName: nil,
                address1: nil,
                address2: nil,
                address3: nil,
                city: nil,
                state: nil,
                postalCode: nil,
                country: nil,
                company: nil,
                email: nil,
                phone: nil,
                ssn: ssn,
                username: nil,
                passportNumber: nil,
                licenseNumber: nil
            ),
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    static func plainItem() -> FfiVaultItem {
        FfiVaultItem(
            id: "plain-1",
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: "Plain Site",
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: "alice-plain",
                password: plainPassword,
                totp: nil,
                uris: [FfiVaultLoginUri(uri: "https://plainsite.org", matchType: nil)],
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

    func call(_ method: String, _ params: [String: JSONValue]) async throws -> (response: NativeMessagingResponse, wire: String) {
        requestCount += 1
        let request = NativeMessagingRequest(id: .string("\(method)-\(requestCount)"), method: method, params: .object(params))
        let codesBefore = Self.currentTotpCodes()
        let data = await dispatcher.dispatch(requestData: try JSONEncoder().encode(request))
        lastTotpCodes = codesBefore.union(Self.currentTotpCodes())
        return (try JSONDecoder().decode(NativeMessagingResponse.self, from: data), String(decoding: data, as: UTF8.self))
    }

    private var lastTotpCodes: Set<String> = []

    static func currentTotpCodes() -> Set<String> {
        let now = UInt64(Date.now.timeIntervalSince1970)
        return Set([now, now + 30].compactMap { try? RealCoffeeCore.generateTotp(secret: totpSeed, timestampSecs: $0).code })
    }

    func leakedSecrets(_ wire: String) -> [String] {
        let canaries = [Self.password, Self.totpSeed, Self.note, Self.hidden, Self.cardNumber, Self.cardCode, Self.ssn]
            + Array(lastTotpCodes)
        return canaries.filter { wire.contains($0) }
    }

    var storedRepromptItem: FfiVaultItem? {
        engine.storedItems.first { $0.id == "rp-1" }
    }
}

func repromptResultObject(_ response: NativeMessagingResponse) -> [String: JSONValue] {
    if case .object(let object) = response.result {
        return object
    }
    return [:]
}

func repromptAuthenticatorFlags(_ authenticatorDataB64Url: String) throws -> UInt8 {
    var base64 = authenticatorDataB64Url
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    base64.append(String(repeating: "=", count: (4 - base64.count % 4) % 4))
    let data = try #require(Data(base64Encoded: base64))
    return data[32]
}

@Suite
struct NativeMessagingRepromptTests {
    private let userVerifiedFlag: UInt8 = 0x04

    @Test
    @MainActor
    func getItemRedactsARepromptItemToTheSummaryAllowlistAndRecordsNoUsage() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }

        let (redacted, wire) = try await host.call("getItem", ["id": .string("rp-1"), "recordUsage": .bool(true)])
        #expect(redacted.ok)
        #expect(host.leakedSecrets(wire).isEmpty)
        let object = repromptResultObject(redacted)
        #expect(Set(object.keys).isSubset(of: RepromptHost.summaryAllowlist))
        #expect(object["requiresReprompt"] == .bool(true))
        #expect(object["reprompt"] == .int(1))
        #expect(object["id"] == .string("rp-1"))
        #expect(object["name"] == .string("Reprompt Bank"))
        #expect(object["username"] == .string("alice-rp"))
        #expect(object["hasTotp"] == .bool(true))
        #expect(host.store.frecency["rp-1"] == nil)

        let (plain, plainWire) = try await host.call("getItem", ["id": .string("plain-1")])
        #expect(plain.ok)
        #expect(plainWire.contains(RepromptHost.plainPassword))
        #expect(repromptResultObject(plain)["requiresReprompt"] == nil)
    }

    @Test
    @MainActor
    func getItemWithMasterPasswordReleasesSecretsOnlyForTheRightPassword() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }
        let epoch = host.store.sessionEpoch
        let tokens = try host.engine.exportSessionForKeystore()
        let itemCount = host.store.items.count

        let (wrong, wrongWire) = try await host.call(
            "getItemWithMasterPassword",
            ["id": .string("rp-1"), "masterPassword": .string(RepromptHost.wrongPassword), "recordUsage": .bool(true)]
        )
        #expect(!wrong.ok)
        #expect(wrong.error?.code == .authFailed)
        #expect(host.leakedSecrets(wrongWire).isEmpty)
        #expect(!wrongWire.contains(RepromptHost.wrongPassword))
        #expect(host.store.status == .unlocked)
        #expect(host.store.sessionEpoch == epoch)
        #expect(host.store.items.count == itemCount)
        #expect(host.engine.lockCallCount == 0)
        #expect(try host.engine.exportSessionForKeystore() == tokens)
        #expect(host.store.frecency["rp-1"] == nil)

        let (empty, _) = try await host.call(
            "getItemWithMasterPassword",
            ["id": .string("rp-1"), "masterPassword": .string("")]
        )
        #expect(empty.error?.code == .invalidRequest)

        let (right, rightWire) = try await host.call(
            "getItemWithMasterPassword",
            ["id": .string("rp-1"), "masterPassword": .string(RepromptHost.masterPassword), "recordUsage": .bool(true)]
        )
        #expect(right.ok)
        #expect(!rightWire.contains(RepromptHost.masterPassword))
        let detail = try right.decodeResult(NativeVaultItemDetail.self)
        #expect(detail.login?.password == RepromptHost.password)
        #expect(detail.login?.totp == RepromptHost.totpSeed)
        #expect(detail.notes == RepromptHost.note)
        #expect(detail.card?.number == RepromptHost.cardNumber)
        #expect(detail.identity?.ssn == RepromptHost.ssn)
        #expect(detail.fields.contains { $0.value == RepromptHost.hidden })
        #expect(detail.totpCode?.code.count == 6)
        #expect(host.store.frecency["rp-1"]?.useCount == 1)
        #expect(host.engine.verifyMasterPasswordCallCount == 2)

        try await host.store.lock()
        let (locked, lockedWire) = try await host.call(
            "getItemWithMasterPassword",
            ["id": .string("rp-1"), "masterPassword": .string(RepromptHost.masterPassword)]
        )
        #expect(locked.error?.code == .locked)
        #expect(host.leakedSecrets(lockedWire).isEmpty)
        #expect(host.store.status == .locked)
    }

    @Test
    @MainActor
    func verifyMasterPasswordChangesNothingAndReportsLockedWhileLocked() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }
        let epoch = host.store.sessionEpoch

        let (wrong, wrongWire) = try await host.call("verifyMasterPassword", ["masterPassword": .string(RepromptHost.wrongPassword)])
        #expect(wrong.error?.code == .authFailed)
        #expect(!wrongWire.contains(RepromptHost.wrongPassword))
        #expect(host.store.status == .unlocked)
        #expect(host.store.sessionEpoch == epoch)
        #expect(host.engine.lockCallCount == 0)

        let (right, _) = try await host.call("verifyMasterPassword", ["masterPassword": .string(RepromptHost.masterPassword)])
        #expect(right.ok)
        #expect(repromptResultObject(right) == ["verified": .bool(true)])
        #expect(host.store.status == .unlocked)
        #expect(host.store.sessionEpoch == epoch)

        try await host.store.lock()
        let (locked, _) = try await host.call("verifyMasterPassword", ["masterPassword": .string(RepromptHost.masterPassword)])
        #expect(locked.error?.code == .locked)
        #expect(host.store.status == .locked)
    }

    @Test
    @MainActor
    func aVerifiedRequestIsNotReplayedForTheNextRequest() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }

        let (verified, verifiedWire) = try await host.call(
            "getItemWithMasterPassword",
            ["id": .string("rp-1"), "masterPassword": .string(RepromptHost.masterPassword)]
        )
        #expect(verified.ok)
        #expect(verifiedWire.contains(RepromptHost.password))

        let (again, againWire) = try await host.call("getItem", ["id": .string("rp-1")])
        #expect(again.ok)
        #expect(repromptResultObject(again)["requiresReprompt"] == .bool(true))
        #expect(host.leakedSecrets(againWire).isEmpty)

        let (totp, totpWire) = try await host.call("generateTotp", ["itemId": .string("rp-1"), "timestampSecs": .int(59)])
        #expect(totp.error?.code.rawValue == "repromptRequired")
        #expect(host.leakedSecrets(totpWire).isEmpty)
    }

    @Test
    @MainActor
    func generateTotpByItemIdNeedsTheMasterPasswordForARepromptItem() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }
        let expected = try RealCoffeeCore.generateTotp(secret: RepromptHost.totpSeed, timestampSecs: 59).code

        for key in ["itemId", "id"] {
            let (refused, wire) = try await host.call("generateTotp", [key: .string("rp-1"), "timestampSecs": .int(59)])
            #expect(!refused.ok)
            #expect(refused.error?.code.rawValue == "repromptRequired")
            #expect(!wire.contains(expected))
            #expect(host.leakedSecrets(wire).isEmpty)
        }

        let (wrong, wrongWire) = try await host.call(
            "generateTotp",
            ["itemId": .string("rp-1"), "timestampSecs": .int(59), "masterPassword": .string(RepromptHost.wrongPassword)]
        )
        #expect(wrong.error?.code == .authFailed)
        #expect(!wrongWire.contains(expected))
        #expect(!wrongWire.contains(RepromptHost.wrongPassword))
        #expect(host.store.status == .unlocked)

        let (right, _) = try await host.call(
            "generateTotp",
            ["itemId": .string("rp-1"), "timestampSecs": .int(59), "masterPassword": .string(RepromptHost.masterPassword)]
        )
        #expect(right.ok)
        #expect(try right.decodeResult(NativeTotpResult.self).code == expected)

        let (raw, _) = try await host.call("generateTotp", ["secret": .string(RepromptHost.totpSeed), "timestampSecs": .int(59)])
        #expect(try raw.decodeResult(NativeTotpResult.self).code == expected)
    }

    @Test
    @MainActor
    func updateItemOnARepromptItemNeedsTheMasterPasswordAndLeavesTheItemUnchangedOtherwise() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }
        let original = try #require(host.storedRepromptItem)

        let (refused, refusedWire) = try await host.call("updateItem", ["id": .string("rp-1"), "reprompt": .int(0)])
        #expect(!refused.ok)
        #expect(refused.error?.code.rawValue == "repromptRequired")
        #expect(host.leakedSecrets(refusedWire).isEmpty)
        #expect(host.storedRepromptItem == original)

        let (wrong, wrongWire) = try await host.call(
            "updateItem",
            ["id": .string("rp-1"), "reprompt": .int(0), "masterPassword": .string(RepromptHost.wrongPassword)]
        )
        #expect(wrong.error?.code == .authFailed)
        #expect(host.leakedSecrets(wrongWire).isEmpty)
        #expect(host.storedRepromptItem == original)
        #expect(host.store.status == .unlocked)

        let (stillReprompt, stillWire) = try await host.call(
            "updateItem",
            ["id": .string("rp-1"), "name": .string("Renamed Bank"), "masterPassword": .string(RepromptHost.masterPassword)]
        )
        #expect(stillReprompt.ok)
        #expect(stillWire.contains(RepromptHost.password))
        #expect(host.storedRepromptItem?.name == "Renamed Bank")
        #expect(host.storedRepromptItem?.reprompt == 1)

        let (cleared, _) = try await host.call(
            "updateItem",
            ["id": .string("rp-1"), "reprompt": .int(0), "masterPassword": .string(RepromptHost.masterPassword)]
        )
        #expect(cleared.ok)
        #expect(host.storedRepromptItem?.reprompt == 0)
    }

    @Test
    @MainActor
    func turningRepromptOnOrCreatingARepromptItemAnswersWithTheRedactedShape() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }

        let (protected, protectedWire) = try await host.call("updateItem", ["id": .string("plain-1"), "reprompt": .int(1)])
        #expect(protected.ok)
        #expect(!protectedWire.contains(RepromptHost.plainPassword))
        #expect(repromptResultObject(protected)["requiresReprompt"] == .bool(true))
        #expect(Set(repromptResultObject(protected).keys).isSubset(of: RepromptHost.summaryAllowlist))

        let (created, createdWire) = try await host.call(
            "createItem",
            [
                "name": .string("New Protected"),
                "reprompt": .int(1),
                "notes": .string(RepromptHost.note),
                "login": .object(["username": .string("bob"), "password": .string(RepromptHost.password)]),
            ]
        )
        #expect(created.ok)
        #expect(host.leakedSecrets(createdWire).isEmpty)
        #expect(repromptResultObject(created)["requiresReprompt"] == .bool(true))
        #expect(Set(repromptResultObject(created).keys).isSubset(of: RepromptHost.summaryAllowlist))
    }

    @Test
    @MainActor
    func listSearchAndPasskeyListCarryNoRepromptSecrets() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }

        let (list, listWire) = try await host.call("listItemsForUri", ["uri": .string("https://bank.example.com")])
        #expect(list.ok)
        #expect(try list.decodeResult(NativeItemListResult.self).items.map(\.id) == ["rp-1"])
        #expect(host.leakedSecrets(listWire).isEmpty)

        let (search, searchWire) = try await host.call("searchItems", ["query": .string("bank")])
        #expect(search.ok)
        #expect(try search.decodeResult(NativeItemListResult.self).items.map(\.id).contains("rp-1"))
        #expect(host.leakedSecrets(searchWire).isEmpty)

        let (passkeys, passkeysWire) = try await host.call("passkey_list", ["rpId": .string("bank.example.com")])
        #expect(passkeys.ok)
        #expect(host.leakedSecrets(passkeysWire).isEmpty)
    }

    @MainActor
    private func passkeyCreateParams(_ overrides: [String: JSONValue] = [:]) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "rpId": .string("example.com"),
            "userHandle": .string("dXNlci1oYW5kbGUtMQ"),
            "userName": .string("alice@example.com"),
            "challenge": .string("cmVnLWNoYWxsZW5nZS0x"),
            "origin": .string("https://example.com"),
        ]
        params.merge(overrides) { _, new in new }
        return params
    }

    @MainActor
    private func assertParams(itemId: String?, credentialId: String, _ overrides: [String: JSONValue] = [:]) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "credentialId": .string(credentialId),
            "rpId": .string("example.com"),
            "challenge": .string("YXNzZXJ0LWNoYWxsZW5nZS0x"),
            "origin": .string("https://example.com"),
        ]
        if let itemId {
            params["itemId"] = .string(itemId)
        }
        params.merge(overrides) { _, new in new }
        return params
    }

    @Test
    @MainActor
    func passkeyCreateOnARepromptItemIsRefusedBeforeTouchID() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }
        let touchIdBefore = host.biometrics.authenticateCallCount

        let (refused, _) = try await host.call(
            "passkey_create",
            passkeyCreateParams(["targetItemId": .string("rp-1"), "requireUserVerification": .bool(true)])
        )
        #expect(!refused.ok)
        #expect(refused.error?.code.rawValue == "repromptRequired")
        #expect(host.biometrics.authenticateCallCount == touchIdBefore)
        #expect(host.storedRepromptItem?.login?.fido2Credentials.isEmpty == true)
    }

    @Test
    @MainActor
    func aPasskeyOnARepromptItemIsNeitherListedNorSignedWithOrWithoutItemId() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }

        let (created, _) = try await host.call("passkey_create", passkeyCreateParams())
        let passkey = try created.decodeResult(NativePasskeyCreateResult.self)
        let index = try #require(host.engine.storedItems.firstIndex { $0.id == passkey.itemId })
        host.engine.storedItems[index].reprompt = 1
        _ = try await host.store.sync()
        let counterBefore = host.engine.storedItems[index].login?.fido2Credentials.first?.counter
        let touchIdBefore = host.biometrics.authenticateCallCount

        let (list, _) = try await host.call("passkey_list", ["rpId": .string("example.com")])
        #expect(list.ok)
        #expect(try list.decodeResult(NativePasskeyListResult.self).passkeys.isEmpty)

        for itemId in [passkey.itemId, nil] {
            let (refused, wire) = try await host.call(
                "passkey_assert",
                assertParams(itemId: itemId, credentialId: passkey.rawId, ["requireUserVerification": .bool(true)])
            )
            #expect(!refused.ok)
            #expect(refused.error?.code.rawValue == "repromptRequired")
            #expect(!wire.contains("signature"))
        }
        #expect(host.biometrics.authenticateCallCount == touchIdBefore)
        #expect(host.engine.storedItems[index].login?.fido2Credentials.first?.counter == counterBefore)
        #expect(host.store.frecency[passkey.itemId] == nil)
    }

    @Test
    @MainActor
    func passkeyAssertWithoutItemIdSignsWithTheOneResolvedItemOrRefuses() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }

        let (created, _) = try await host.call("passkey_create", passkeyCreateParams())
        let passkey = try created.decodeResult(NativePasskeyCreateResult.self)

        let (signed, _) = try await host.call("passkey_assert", assertParams(itemId: nil, credentialId: passkey.rawId))
        #expect(signed.ok)
        #expect(try signed.decodeResult(NativePasskeyAssertResult.self).itemId == passkey.itemId)

        let (unknown, _) = try await host.call("passkey_assert", assertParams(itemId: nil, credentialId: "AAAAAAAAAAAAAAAAAAAAAA"))
        #expect(unknown.error?.code == .notFound)

        let (otherRp, _) = try await host.call(
            "passkey_assert",
            assertParams(itemId: nil, credentialId: passkey.rawId, ["rpId": .string("other.example"), "origin": .string("https://other.example")])
        )
        #expect(!otherRp.ok)
    }

    @Test(arguments: [
        ("required", true, true),
        ("preferred", true, true),
        ("preferred", false, false),
        ("discouraged", true, false),
    ])
    @MainActor
    func userVerificationPreferenceMapsToHostVerification(
        preference: String,
        biometryAvailable: Bool,
        expectVerified: Bool
    ) async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }
        host.biometrics.available = biometryAvailable
        let touchIdBefore = host.biometrics.authenticateCallCount

        let (created, _) = try await host.call("passkey_create", passkeyCreateParams(["userVerification": .string(preference)]))
        #expect(created.ok)
        let createResult = try created.decodeResult(NativePasskeyCreateResult.self)
        #expect((try repromptAuthenticatorFlags(createResult.authenticatorData) & userVerifiedFlag != 0) == expectVerified)
        #expect(host.biometrics.authenticateCallCount == touchIdBefore + (expectVerified ? 1 : 0))

        let (asserted, _) = try await host.call(
            "passkey_assert",
            assertParams(itemId: createResult.itemId, credentialId: createResult.rawId, ["userVerification": .string(preference)])
        )
        #expect(asserted.ok)
        let assertResult = try asserted.decodeResult(NativePasskeyAssertResult.self)
        #expect((try repromptAuthenticatorFlags(assertResult.authenticatorData) & userVerifiedFlag != 0) == expectVerified)
        #expect(host.biometrics.authenticateCallCount == touchIdBefore + (expectVerified ? 2 : 0))
    }

    @Test
    @MainActor
    func userVerificationFailuresFailTheCeremonyExceptPreferredWithoutBiometry() async throws {
        let host = try await RepromptHost()
        defer { host.tearDown() }

        host.biometrics.nextResult = .failure(.unavailable("No biometry enrolled"))
        let (requiredUnavailable, _) = try await host.call("passkey_create", passkeyCreateParams(["userVerification": .string("required")]))
        #expect(requiredUnavailable.error?.code == .biometricsUnavailable)

        let (preferredUnavailable, _) = try await host.call(
            "passkey_create",
            passkeyCreateParams(["userVerification": .string("preferred"), "userHandle": .string("dXNlci1oYW5kbGUtMg")])
        )
        #expect(preferredUnavailable.ok)
        let unverified = try preferredUnavailable.decodeResult(NativePasskeyCreateResult.self)
        #expect(try repromptAuthenticatorFlags(unverified.authenticatorData) & userVerifiedFlag == 0)

        for failure in [BiometricAuthError.cancelled, .userFallback, .failed("Not recognized")] {
            host.biometrics.nextResult = .failure(failure)
            let (preferredFailed, _) = try await host.call("passkey_create", passkeyCreateParams(["userVerification": .string("preferred")]))
            #expect(!preferredFailed.ok)
        }

        host.biometrics.nextResult = .success(())
        let (unknown, _) = try await host.call("passkey_create", passkeyCreateParams(["userVerification": .string("sometimes")]))
        #expect(unknown.error?.code == .invalidRequest)
        #expect(host.engine.storedItems.filter { !($0.login?.fido2Credentials.isEmpty ?? true) }.count == 1)
    }

    @Test
    @MainActor
    func aLockWhileTheVerificationIsSuspendedReturnsLockedWithoutSecrets() async throws {
        for relock in [false, true] {
            let host = try await RepromptHost()
            let gate = OneShotGate()
            host.engine.verifyGate = gate
            let pending = Task { @MainActor in
                try await host.call(
                    "getItemWithMasterPassword",
                    ["id": .string("rp-1"), "masterPassword": .string(RepromptHost.masterPassword)]
                )
            }
            try await gate.waitUntilEntered()
            try await host.store.lock()
            if relock {
                try await host.store.unlockWithPassword(RepromptHost.masterPassword)
            }
            gate.open()

            let (response, wire) = try await pending.value
            #expect(!response.ok)
            #expect(response.error?.code == .locked)
            #expect(host.leakedSecrets(wire).isEmpty)
            #expect(host.store.status == (relock ? .unlocked : .locked))
            host.tearDown()
        }
    }

    @Test
    func theNewMethodsAreNotLockSafe() {
        for method: NativeMessagingMethod in [.verifyMasterPassword, .getItemWithMasterPassword, .getItem, .generateTotp, .updateItem] {
            #expect(!NativeMessagingSession.lockSafeMethods.contains(method))
        }
    }
}
