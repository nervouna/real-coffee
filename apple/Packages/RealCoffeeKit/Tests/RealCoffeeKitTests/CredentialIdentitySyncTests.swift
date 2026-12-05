import AuthenticationServices
import Foundation
import Testing
@testable import RealCoffeeKit

final class MockCredentialIdentityStore: CredentialIdentityStoreClient, @unchecked Sendable {
    private let lock = NSLock()
    var currentState: CredentialIdentityStoreState
    var storedIdentities: [ASPasswordCredentialIdentity] = []
    var replaceCalls: [[ASPasswordCredentialIdentity]] = []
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

    func replaceCredentialIdentities(_ identities: [ASPasswordCredentialIdentity]) async throws {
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

private func makeTestLogin(
    id: String,
    name: String,
    username: String? = "alice",
    password: String? = "Secret!123",
    totp: String? = nil,
    uris: [(String?, UInt8?)] = [],
    favorite: Bool = false,
    deletedDate: String? = nil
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
            fido2Credentials: []
        ),
        secureNote: nil,
        card: nil,
        identity: nil,
        passwordHistory: [],
        collectionIds: [],
        revisionDate: nil,
        creationDate: nil,
        deletedDate: deletedDate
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
}
