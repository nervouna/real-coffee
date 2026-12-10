import AuthenticationServices
import Foundation
import Testing
@testable import RealCoffeeKit

final class MockCredentialIdentityStore: CredentialIdentityStoreClient, @unchecked Sendable {
    private let lock = NSLock()
    var currentState: CredentialIdentityStoreState
    var storedIdentities: [any ASCredentialIdentity] = []
    var replaceCalls: [[any ASCredentialIdentity]] = []
    var removeAllCallCount = 0
    var nextError: Error?

    init(
        isEnabled: Bool = true,
        supportsIncrementalUpdates: Bool = false
    ) {
        self.currentState = CredentialIdentityStoreState(
            isEnabled: isEnabled,
            supportsIncrementalUpdates: supportsIncrementalUpdates
        )
    }

    func state() async -> CredentialIdentityStoreState {
        lock.withLock { currentState }
    }

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {
        try lock.withLock {
            if let nextError {
                throw nextError
            }
            replaceCalls.append(identities)
            storedIdentities = identities
        }
    }

    func removeAllCredentialIdentities() async throws {
        try lock.withLock {
            if let nextError {
                throw nextError
            }
            removeAllCallCount += 1
            storedIdentities = []
        }
    }
}

actor HeldStateCredentialIdentityStore: CredentialIdentityStoreClient {
    enum Write: Equatable {
        case replace([String])
        case removeAll
    }

    private(set) var writes: [Write] = []
    private var holdsNextState = false
    private var heldState: CheckedContinuation<Void, Never>?

    var isHoldingState: Bool {
        heldState != nil
    }

    var storedRecordIdentifiers: [String] {
        var stored: [String] = []
        for write in writes {
            switch write {
            case let .replace(identifiers):
                stored = identifiers
            case .removeAll:
                stored = []
            }
        }
        return stored
    }

    func holdNextState() {
        holdsNextState = true
    }

    func releaseState() {
        heldState?.resume()
        heldState = nil
    }

    func state() async -> CredentialIdentityStoreState {
        if holdsNextState {
            holdsNextState = false
            await withCheckedContinuation { heldState = $0 }
        }
        return CredentialIdentityStoreState(isEnabled: true, supportsIncrementalUpdates: false)
    }

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {
        writes.append(.replace(identities.compactMap(\.recordIdentifier)))
    }

    func removeAllCredentialIdentities() async throws {
        writes.append(.removeAll)
    }
}

private func waitUntil(
    within limit: Duration = .seconds(10),
    _ condition: () async -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now + limit
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            return false
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private func makeTestLogin(
    id: String,
    name: String,
    username: String? = "alice",
    password: String? = "Secret!123",
    totp: String? = nil,
    uris: [(String?, UInt8?)] = [],
    fido2Credentials: [FfiVaultFido2Credential] = [],
    favorite: Bool = false,
    deletedDate: String? = nil,
    isApiCredential: Bool = false
) -> FfiVaultItem {
    FfiVaultItem(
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
            uris: uris.map { FfiVaultLoginUri(uri: $0.0, matchType: $0.1) },
            passwordRevisionDate: nil,
            fido2Credentials: fido2Credentials
        ),
        secureNote: nil,
        card: nil,
        identity: nil,
        sshKey: nil,
        passwordHistory: [],
        collectionIds: [],
        revisionDate: nil,
        creationDate: nil,
        deletedDate: deletedDate,
        isApiCredential: isApiCredential
    )
}

private func makeTestFido2Credential(
    credentialId: String?,
    rpId: String?,
    userName: String? = "octocat",
    userDisplayName: String? = nil,
    userHandle: String? = "dXNlci0x",
    creationDate: String? = "2026-12-05T00:00:00Z"
) -> FfiVaultFido2Credential {
    FfiVaultFido2Credential(
        credentialId: credentialId,
        keyType: "public-key",
        keyAlgorithm: "ECDSA",
        keyCurve: "P-256",
        keyValue: "dGVzdC1rZXk",
        rpId: rpId,
        userHandle: userHandle,
        userName: userName,
        counter: "0",
        rpName: rpId,
        userDisplayName: userDisplayName,
        discoverable: "true",
        creationDate: creationDate
    )
}

@Suite
struct CredentialIdentitySyncTests {
    @Test
    func serviceIdentifierToTargetUriConversionHandlesDomainUrlAppAndEmpty() {
        let domainId = ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)
        #expect(AutoFillCredentialMapper.targetUri(from: domainId) == "https://github.com")

        let subdomainId = ASCredentialServiceIdentifier(identifier: "gist.github.com", type: .domain)
        #expect(AutoFillCredentialMapper.targetUri(from: subdomainId) == "https://gist.github.com")

        let ipv6Id = ASCredentialServiceIdentifier(identifier: "::1", type: .domain)
        #expect(AutoFillCredentialMapper.targetUri(from: ipv6Id) == "https://[::1]")

        let urlId = ASCredentialServiceIdentifier(
            identifier: "https://app.example.com:8443/login?next=1",
            type: .URL
        )
        #expect(AutoFillCredentialMapper.targetUri(from: urlId) == "https://app.example.com:8443/login?next=1")

        let bareUrlId = ASCredentialServiceIdentifier(identifier: "example.com/auth", type: .URL)
        #expect(AutoFillCredentialMapper.targetUri(from: bareUrlId) == "https://example.com/auth")

        let emptyId = ASCredentialServiceIdentifier(identifier: "   \n ", type: .domain)
        #expect(AutoFillCredentialMapper.targetUri(from: emptyId) == nil)

        if #available(macOS 26.2, iOS 26.2, *) {
            let appId = ASCredentialServiceIdentifier(identifier: "com.example.MacApp", type: .app)
            #expect(AutoFillCredentialMapper.targetUri(from: appId) == "iosapp://com.example.MacApp")
        }

        let ordered = AutoFillCredentialMapper.targetUris(from: [
            subdomainId,
            domainId,
            ASCredentialServiceIdentifier(identifier: "gist.github.com", type: .domain),
            emptyId,
        ])
        #expect(ordered == ["https://gist.github.com", "https://github.com"])
    }

    @Test
    @available(macOS 15.0, iOS 18.0, *)
    func anApiCredentialRegistersNoIdentityOfAnyKindWhileAPlainLoginBesideItDoes() {
        let api = makeTestLogin(
            id: "api-1",
            name: "API Key",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://api.example", nil)],
            fido2Credentials: [makeTestFido2Credential(credentialId: "AQID", rpId: "api.example")],
            isApiCredential: true
        )
        let plain = makeTestLogin(
            id: "plain-1",
            name: "Plain",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://plain.example", nil)],
            fido2Credentials: [makeTestFido2Credential(credentialId: "BAUG", rpId: "plain.example")]
        )

        #expect(AutoFillCredentialMapper.credentialIdentities(from: [api]).isEmpty)
        #expect(AutoFillCredentialMapper.passkeyCredentialIdentities(from: [api]).isEmpty)
        #expect(AutoFillCredentialMapper.oneTimeCodeCredentialIdentities(from: [api]).isEmpty)
        #expect(AutoFillCredentialMapper.allCredentialIdentities(from: [api]).isEmpty)

        let all = AutoFillCredentialMapper.allCredentialIdentities(from: [api, plain])
        #expect(all.count == 3)
        #expect(all.allSatisfy { $0.recordIdentifier?.contains("api-1") != true })
    }

    @Test
    func loginItemMappingToPasswordCredentialIdentitiesRespectsMatchModesAndFilters() {
        let validItem = makeTestLogin(
            id: "item-1",
            name: "GitHub",
            username: "octocat",
            password: "pw",
            uris: [
                ("https://github.com/login", nil),
                ("https://github.com/settings", 0),
                ("https://gist.github.com/auth", 1),
                ("https://api.github.com:8443/token", 3),
                ("https://never.github.com", 5),
                ("^https://.*\\.github\\.com$", 4),
                ("https://unknown-mode.example", 99),
                ("androidapp://com.github.android", nil),
                ("iosapp://com.github.ios", nil),
            ],
            favorite: true
        )
        let trashedItem = makeTestLogin(
            id: "item-deleted",
            name: "Deleted",
            uris: [("https://deleted.example", nil)],
            deletedDate: "2026-12-01T00:00:00Z"
        )
        let emptyCredItem = makeTestLogin(
            id: "item-empty",
            name: "No Secret",
            username: "",
            password: "",
            uris: [("https://empty.example", nil)]
        )
        let noteItem = FfiVaultItem(
            id: "note-1",
            organizationId: nil,
            folderId: nil,
            cipherType: .secureNote,
            name: "Note",
            notes: "secret",
            favorite: false,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: FfiVaultSecureNote(noteType: 0),
            card: nil,
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
        let frequentItem = makeTestLogin(
            id: "item-2",
            name: "Frequent",
            username: "bob",
            password: "pw2",
            uris: [("example.org", nil)],
            favorite: false
        )

        let frecency: [String: FfiFrecencyEntry] = [
            "item-1": FfiFrecencyEntry(useCount: 3, lastUsedUnixSecs: 1_765_000_000),
            "item-2": FfiFrecencyEntry(useCount: 15, lastUsedUnixSecs: 1_765_000_000),
        ]

        let identities = AutoFillCredentialMapper.credentialIdentities(
            from: [validItem, trashedItem, emptyCredItem, noteItem, frequentItem],
            frecency: frecency
        )

        #expect(identities.count == 5)
        let item1Identities = identities.filter { $0.recordIdentifier == "item-1" }
        #expect(item1Identities.count == 4)
        #expect(item1Identities.allSatisfy { $0.user == "octocat" })
        #expect(item1Identities.allSatisfy { $0.rank > (identities.first { $0.recordIdentifier == "item-2" }?.rank ?? 0) })

        let servicePairs = item1Identities.map { ($0.serviceIdentifier.type, $0.serviceIdentifier.identifier) }
        #expect(servicePairs.contains(where: { $0.0 == .domain && $0.1 == "github.com" }))
        #expect(servicePairs.contains(where: { $0.0 == .URL && $0.1 == "https://gist.github.com" }))
        #expect(servicePairs.contains(where: { $0.0 == .URL && $0.1 == "https://api.github.com:8443/token" }))
        #expect(servicePairs.contains(where: { $0.0 == .domain && $0.1 == "com.github.ios" }))

        let item2Identity = identities.first { $0.recordIdentifier == "item-2" }
        #expect(item2Identity?.serviceIdentifier.type == .domain)
        #expect(item2Identity?.serviceIdentifier.identifier == "example.org")
        #expect(item2Identity?.rank == 15)
    }

    @Test
    func credentialIdentitySyncServiceRespectsDisabledStoreAndSyncsEnabledStore() async throws {
        let mockStore = MockCredentialIdentityStore(isEnabled: false)
        let service = CredentialIdentitySyncService(store: mockStore)
        let items = [
            makeTestLogin(id: "1", name: "GitHub", uris: [("https://github.com", nil)]),
        ]

        try await service.sync(items: items, frecency: [:])
        try await service.clearAll()
        #expect(mockStore.replaceCalls.isEmpty)
        #expect(mockStore.removeAllCallCount == 0)

        mockStore.currentState = CredentialIdentityStoreState(isEnabled: true, supportsIncrementalUpdates: false)
        try await service.sync(items: items, frecency: [:])
        #expect(mockStore.replaceCalls.count == 1)
        #expect(mockStore.storedIdentities.map(\.recordIdentifier) == ["1"])

        try await service.clearAll()
        #expect(mockStore.removeAllCallCount == 1)
        #expect(mockStore.storedIdentities.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func clearAllLeavesNoIdentitiesFromASyncRequestedBeforeIt() async throws {
        let identityStore = HeldStateCredentialIdentityStore()
        let service = CredentialIdentitySyncService(store: identityStore)
        let items = [makeTestLogin(id: "before-sign-out", name: "GitHub", uris: [("https://github.com", nil)])]
        await identityStore.holdNextState()

        let olderSync = Task { try await service.sync(items: items) }
        #expect(try await waitUntil { await identityStore.isHoldingState })
        let signOut = Task { try await service.clearAll() }
        _ = try await waitUntil(within: .milliseconds(500)) { await !identityStore.writes.isEmpty }
        await identityStore.releaseState()
        try await olderSync.value
        try await signOut.value

        #expect(await identityStore.writes == [.replace(["before-sign-out"]), .removeAll])
        #expect(await identityStore.storedRecordIdentifiers.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func laterSyncIdentitiesWinOverAnEarlierSync() async throws {
        let identityStore = HeldStateCredentialIdentityStore()
        let service = CredentialIdentitySyncService(store: identityStore)
        let olderItems = [makeTestLogin(id: "older", name: "GitHub", uris: [("https://github.com", nil)])]
        let newerItems = [makeTestLogin(id: "newer", name: "GitLab", uris: [("https://gitlab.com", nil)])]
        await identityStore.holdNextState()

        let activationRefresh = Task { try await service.sync(items: olderItems) }
        #expect(try await waitUntil { await identityStore.isHoldingState })
        let syncAfterEdit = Task { try await service.sync(items: newerItems) }
        _ = try await waitUntil(within: .milliseconds(500)) { await !identityStore.writes.isEmpty }
        await identityStore.releaseState()
        try await activationRefresh.value
        try await syncAfterEdit.value

        #expect(await identityStore.writes == [.replace(["older"]), .replace(["newer"])])
        #expect(await identityStore.storedRecordIdentifiers == ["newer"])
    }

    @Test
    @MainActor
    func vaultStoreHooksSyncIdentitiesOnUnlockSyncMutationsAndClearOnSignOut() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-sync-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = MockVaultEngine()
        engine.storedItems = [
            makeTestLogin(
                id: "login-1",
                name: "GitHub",
                username: "octocat",
                password: "pw1",
                uris: [("https://github.com", nil)]
            ),
        ]
        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let mockCredentialStore = MockCredentialIdentityStore(isEnabled: true)
        let syncService = CredentialIdentitySyncService(store: mockCredentialStore)
        biometrics.attach(to: keychainBackend)

        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(service: environment.keychainService, backend: keychainBackend),
            biometricAuthenticator: biometrics,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: syncService
        )

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(mockCredentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        let replaceCountAfterSignIn = mockCredentialStore.replaceCalls.count
        try await store.lock()
        #expect(mockCredentialStore.removeAllCallCount == 0)
        #expect(mockCredentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        _ = try await store.sync()
        #expect(mockCredentialStore.replaceCalls.count == replaceCountAfterSignIn)
        #expect(mockCredentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        try await store.unlockWithBiometrics()
        #expect(mockCredentialStore.replaceCalls.count == replaceCountAfterSignIn + 1)

        let created = try await store.createItem(
            NewFfiVaultItem(
                organizationId: nil,
                folderId: nil,
                cipherType: .login,
                name: "Example",
                notes: nil,
                favorite: false,
                reprompt: nil,
                fields: [],
                login: FfiVaultLogin(
                    username: "bob",
                    password: "pw2",
                    totp: nil,
                    uris: [FfiVaultLoginUri(uri: "https://example.com", matchType: nil)],
                    passwordRevisionDate: nil,
                    fido2Credentials: []
                ),
                secureNote: nil,
                card: nil,
                identity: nil
            )
        )
        #expect(Set(mockCredentialStore.storedIdentities.compactMap(\.recordIdentifier)) == ["login-1", created.id])

        try await store.softDeleteItem(id: created.id)
        #expect(mockCredentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        try await store.signOut()
        #expect(mockCredentialStore.removeAllCallCount == 1)
        #expect(mockCredentialStore.storedIdentities.isEmpty)
    }

    @Test
    @MainActor
    func refreshWritesIdentitiesWhenStoreEnabledAfterUnlockAndNothingWhenLocked() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-refresh-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = MockVaultEngine()
        engine.storedItems = [
            makeTestLogin(
                id: "login-1",
                name: "GitHub",
                username: "octocat",
                password: "pw1",
                uris: [("https://github.com", nil)]
            ),
        ]
        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let mockCredentialStore = MockCredentialIdentityStore(isEnabled: false)
        biometrics.attach(to: keychainBackend)

        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(service: environment.keychainService, backend: keychainBackend),
            biometricAuthenticator: biometrics,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: mockCredentialStore)
        )

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(mockCredentialStore.replaceCalls.isEmpty)

        mockCredentialStore.currentState = CredentialIdentityStoreState(isEnabled: true, supportsIncrementalUpdates: false)
        await store.refreshCredentialIdentities()
        #expect(mockCredentialStore.replaceCalls.count == 1)
        #expect(mockCredentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        try await store.lock()
        await store.refreshCredentialIdentities()
        #expect(mockCredentialStore.replaceCalls.count == 1)
    }

    @Test
    func liveSystemCredentialIdentityStoreUnsignedSafety() async throws {
        let items = [
            makeTestLogin(id: "live-1", name: "GitHub", uris: [("https://github.com", nil)]),
        ]
        let entitledCheckedService = CredentialIdentitySyncService()
        #if os(iOS)
        #expect(await entitledCheckedService.isEnabled() == false)
        #endif
        try await entitledCheckedService.sync(items: items, frecency: [:])
        try await entitledCheckedService.clearAll()

        #if os(macOS)
        let directXpcService = CredentialIdentitySyncService(
            store: SystemCredentialIdentityStore(requireEntitlement: false)
        )
        try await directXpcService.sync(items: items, frecency: [:])
        try await directXpcService.clearAll()
        #endif
    }

    #if os(macOS)
    @Test
    func containingAppSigningConfigurationGrantsTheEntitlementTheIdentityStoreGuardChecks() throws {
        let appleDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let projectSpec = try String(
            contentsOf: appleDirectory.appendingPathComponent("project.yml"),
            encoding: .utf8
        )

        var entitlementsByTarget: [String: String] = [:]
        var inTargets = false
        var currentTarget: String?
        for line in projectSpec.split(separator: "\n") {
            if !line.hasPrefix(" ") {
                inTargets = line == "targets:"
                currentTarget = nil
                continue
            }
            guard inTargets else {
                continue
            }
            if line.hasPrefix("  "), !line.hasPrefix("   "), line.hasSuffix(":") {
                currentTarget = String(line.dropFirst(2).dropLast())
            } else if let currentTarget, let marker = line.range(of: "CODE_SIGN_ENTITLEMENTS:") {
                entitlementsByTarget[currentTarget] = line[marker.upperBound...]
                    .trimmingCharacters(in: .whitespaces)
            }
        }

        for containingApp in ["RealCoffee", "RealCoffeeiOS"] {
            let relativePath = try #require(entitlementsByTarget[containingApp])
            let data = try Data(contentsOf: appleDirectory.appendingPathComponent(relativePath))
            let entitlements = try #require(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            )
            #expect(entitlements[SystemCredentialIdentityStore.autoFillEntitlement] as? Bool == true)
        }
    }
    #endif

    @Test
    func passkeyCredentialIdentitiesEncodeDeterministicRecordIdentifiersAndDecodeCredentials() throws {
        let uuid = try #require(UUID(uuidString: "F81D4FAE-7DEC-11D0-A765-00A0C91E6BF6"))
        let uuidBytes = withUnsafeBytes(of: uuid.uuid) { Data($0) }
        let b64Bytes = Data([0x10, 0x20, 0x30, 0x40, 0x50])
        let b64Encoded = AutoFillCredentialMapper.encodeBase64Url(b64Bytes)

        let itemWithColonId = makeTestLogin(
            id: "vault:item-1",
            name: "GitHub",
            username: "fallback-user",
            password: "pw",
            uris: [("https://github.com", nil)],
            fido2Credentials: [
                makeTestFido2Credential(
                    credentialId: uuid.uuidString.lowercased(),
                    rpId: "GITHUB.COM.",
                    userName: "octocat",
                    userHandle: "dXNlci0x"
                ),
                makeTestFido2Credential(
                    credentialId: "b64.\(b64Encoded)",
                    rpId: "gist.github.com",
                    userName: nil,
                    userDisplayName: nil,
                    userHandle: nil
                ),
                makeTestFido2Credential(
                    credentialId: nil,
                    rpId: "github.com"
                ),
                makeTestFido2Credential(
                    credentialId: b64Encoded,
                    rpId: "   "
                ),
            ],
            favorite: true
        )
        let passkeyOnlyItem = makeTestLogin(
            id: "passkey-only",
            name: "Passkey Only",
            username: nil,
            password: nil,
            uris: [],
            fido2Credentials: [
                makeTestFido2Credential(
                    credentialId: b64Encoded,
                    rpId: "example.org",
                    userName: "alice@example.org",
                    userHandle: "YWxpY2U"
                ),
            ]
        )
        let deletedPasskeyItem = makeTestLogin(
            id: "deleted-pk",
            name: "Deleted",
            fido2Credentials: [
                makeTestFido2Credential(credentialId: b64Encoded, rpId: "deleted.example"),
            ],
            deletedDate: "2026-12-01T00:00:00Z"
        )

        let frecency: [String: FfiFrecencyEntry] = [
            "vault:item-1": FfiFrecencyEntry(useCount: 4, lastUsedUnixSecs: 1_765_000_000),
            "passkey-only": FfiFrecencyEntry(useCount: 9, lastUsedUnixSecs: 1_765_000_000),
        ]

        let passkeyIdentities = AutoFillCredentialMapper.passkeyCredentialIdentities(
            from: [itemWithColonId, passkeyOnlyItem, deletedPasskeyItem],
            frecency: frecency
        )

        #expect(passkeyIdentities.count == 3)

        let first = passkeyIdentities[0]
        #expect(first.relyingPartyIdentifier == "github.com")
        #expect(first.userName == "octocat")
        #expect(first.credentialID == uuidBytes)
        #expect(first.userHandle == Data("user-1".utf8))
        #expect(first.rank == 10_004)
        let parsedFirst = AutoFillCredentialMapper.parsePasskeyRecordIdentifier(first.recordIdentifier)
        #expect(parsedFirst?.itemId == "vault:item-1")
        #expect(parsedFirst?.credentialIdRaw == uuidBytes)
        #expect(
            first.recordIdentifier == AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: "vault:item-1",
                credentialIdRaw: uuidBytes
            )
        )

        let second = passkeyIdentities[1]
        #expect(second.relyingPartyIdentifier == "gist.github.com")
        #expect(second.userName == "fallback-user")
        #expect(second.credentialID == b64Bytes)
        #expect(second.userHandle.isEmpty)

        let third = passkeyIdentities[2]
        #expect(third.relyingPartyIdentifier == "example.org")
        #expect(third.userName == "alice@example.org")
        #expect(third.credentialID == b64Bytes)
        #expect(third.userHandle == Data("alice".utf8))
        #expect(third.rank == 9)

        let combined = AutoFillCredentialMapper.allCredentialIdentities(
            from: [itemWithColonId, passkeyOnlyItem, deletedPasskeyItem],
            frecency: frecency
        )
        #expect(combined.compactMap { $0 as? ASPasswordCredentialIdentity }.count == 1)
        #expect(combined.compactMap { $0 as? ASPasskeyCredentialIdentity }.count == 3)
    }

    @Test
    @available(macOS 15.0, iOS 18.0, *)
    func loginWithTotpYieldsOneOneTimeCodeIdentityPerDistinctServiceIdentifier() {
        let totpItem = makeTestLogin(
            id: "totp-1",
            name: "GitHub",
            username: "octocat",
            totp: "otpauth://totp/GitHub?secret=JBSWY3DPEHPK3PXP",
            uris: [
                ("https://github.com", nil),
                ("https://gist.github.com/login", nil),
                ("https://github.com/sessions", nil),
                ("androidapp://com.github", nil),
            ],
            favorite: true
        )
        let frecency = ["totp-1": FfiFrecencyEntry(useCount: 4, lastUsedUnixSecs: 1_765_000_000)]

        let identities = AutoFillCredentialMapper.oneTimeCodeCredentialIdentities(
            from: [totpItem],
            frecency: frecency
        )

        #expect(identities.map(\.serviceIdentifier.identifier) == ["github.com", "gist.github.com"])
        #expect(identities.allSatisfy { $0.recordIdentifier == "totp-1" })
        #expect(identities.allSatisfy { $0.label == "octocat" })
        #expect(identities.allSatisfy { $0.rank == 10_004 })

        let passwords = AutoFillCredentialMapper.credentialIdentities(from: [totpItem], frecency: frecency)
        #expect(passwords.map(\.serviceIdentifier.identifier) == identities.map(\.serviceIdentifier.identifier))
        #expect(passwords.map(\.rank) == identities.map(\.rank))
    }

    @Test
    @available(macOS 15.0, iOS 18.0, *)
    func oneTimeCodeIdentityLabelFallsBackToItemNameAndSkipsItemsWithoutTotp() {
        let noUsername = makeTestLogin(
            id: "totp-2",
            name: "Work VPN",
            username: nil,
            totp: "JBSWY3DPEHPK3PXP",
            uris: [("https://vpn.example.com", nil)]
        )
        let emptyUsername = makeTestLogin(
            id: "totp-3",
            name: "Bank",
            username: "",
            totp: "JBSWY3DPEHPK3PXP",
            uris: [("https://bank.example", nil)]
        )
        let noTotp = makeTestLogin(id: "plain", name: "Plain", uris: [("https://plain.example", nil)])
        let emptyTotp = makeTestLogin(id: "empty", name: "Empty", totp: "", uris: [("https://empty.example", nil)])
        let noUris = makeTestLogin(id: "no-uri", name: "No URI", totp: "JBSWY3DPEHPK3PXP", uris: [])
        let deleted = makeTestLogin(
            id: "deleted",
            name: "Deleted",
            totp: "JBSWY3DPEHPK3PXP",
            uris: [("https://deleted.example", nil)],
            deletedDate: "2026-12-01T00:00:00Z"
        )

        let identities = AutoFillCredentialMapper.oneTimeCodeCredentialIdentities(
            from: [noUsername, emptyUsername, noTotp, emptyTotp, noUris, deleted]
        )

        #expect(identities.map(\.recordIdentifier) == ["totp-2", "totp-3"])
        #expect(identities.map(\.label) == ["Work VPN", "Bank"])
        #expect(identities.allSatisfy { $0.rank == 0 })
    }

    @Test
    @available(macOS 15.0, iOS 18.0, *)
    func syncStoresOneTimeCodeIdentitiesAlongsidePasswordAndPasskeyIdentitiesAndDropsThemWithTheItem() async throws {
        let totpItem = makeTestLogin(
            id: "totp-1",
            name: "GitHub",
            username: "octocat",
            totp: "JBSWY3DPEHPK3PXP",
            uris: [("https://github.com", nil)],
            fido2Credentials: [makeTestFido2Credential(credentialId: "b64.AQID", rpId: "github.com")]
        )
        let plainItem = makeTestLogin(id: "plain", name: "Plain", uris: [("https://plain.example", nil)])
        let mockStore = MockCredentialIdentityStore(isEnabled: true)
        let service = CredentialIdentitySyncService(store: mockStore)

        try await service.sync(items: [totpItem, plainItem])

        let stored = mockStore.storedIdentities
        #expect(stored.compactMap { $0 as? ASPasswordCredentialIdentity }.map(\.recordIdentifier) == ["totp-1", "plain"])
        #expect(stored.compactMap { $0 as? ASPasskeyCredentialIdentity }.count == 1)
        #expect(stored.compactMap { $0 as? ASOneTimeCodeCredentialIdentity }.map(\.recordIdentifier) == ["totp-1"])
        #expect(mockStore.replaceCalls.count == 1)

        try await service.sync(items: [plainItem])

        #expect(mockStore.storedIdentities.compactMap { $0 as? ASOneTimeCodeCredentialIdentity }.isEmpty)
        #expect(mockStore.replaceCalls.count == 2)
    }

    @Test
    @MainActor
    func credentialIdentitySyncServiceRegistersAndUpdatesPasskeysAlongsidePasswords() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-passkey-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = MockVaultEngine()
        engine.storedItems = [
            makeTestLogin(
                id: "login-1",
                name: "GitHub",
                username: "octocat",
                password: "pw1",
                uris: [("https://github.com", nil)]
            ),
        ]
        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let mockCredentialStore = MockCredentialIdentityStore(isEnabled: true)
        let syncService = CredentialIdentitySyncService(store: mockCredentialStore)
        biometrics.attach(to: keychainBackend)

        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(service: environment.keychainService, backend: keychainBackend),
            biometricAuthenticator: biometrics,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: syncService
        )

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(mockCredentialStore.storedIdentities.compactMap { $0 as? ASPasswordCredentialIdentity }.count == 1)
        #expect(mockCredentialStore.storedIdentities.compactMap { $0 as? ASPasskeyCredentialIdentity }.isEmpty)

        let clientDataJson = Data(#"{"type":"webauthn.create","challenge":"Y2hhbGxlbmdl","origin":"https://example.com","crossOrigin":false}"#.utf8)
        let outcome = try await store.createPasskey(
            FfiCreatePasskeyRequest(
                rpId: "example.com",
                rpName: "Example",
                userHandle: Data("user-handle-1".utf8),
                userName: "alice@example.com",
                userDisplayName: "Alice",
                clientData: .json(clientDataJson: clientDataJson),
                pubKeyCredParams: [-7],
                discoverable: true,
                userVerified: true,
                creationDate: nil,
                targetItemId: nil,
                itemName: "Example Passkey",
                excludeCredentialIds: []
            )
        )

        let syncedPasswords = mockCredentialStore.storedIdentities.compactMap { $0 as? ASPasswordCredentialIdentity }
        let syncedPasskeys = mockCredentialStore.storedIdentities.compactMap { $0 as? ASPasskeyCredentialIdentity }
        #expect(syncedPasswords.contains(where: { $0.recordIdentifier == "login-1" }))
        #expect(syncedPasswords.count == 2)
        #expect(syncedPasskeys.count == 1)
        #expect(syncedPasskeys.first?.relyingPartyIdentifier == "example.com")
        #expect(syncedPasskeys.first?.userName == "alice@example.com")
        #expect(syncedPasskeys.first?.credentialID == outcome.response.credentialIdRaw)
        #expect(
            syncedPasskeys.first?.recordIdentifier == AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: outcome.item.id,
                credentialIdRaw: outcome.response.credentialIdRaw
            )
        )

        var itemWithoutPasskey = outcome.item
        itemWithoutPasskey.login?.fido2Credentials = []
        _ = try await store.updateItem(itemWithoutPasskey)
        #expect(mockCredentialStore.storedIdentities.compactMap { $0 as? ASPasskeyCredentialIdentity }.isEmpty)
    }
}
