import AuthenticationServices
import Foundation
import RealCoffeeKit
import Testing
import UIKit

@MainActor
final class MockiOSExtensionResponder: CredentialProviderExtensionResponding {
    private(set) var completedCredentials: [ASPasswordCredential] = []
    private(set) var cancelledErrors: [NSError] = []
    private(set) var extensionConfigurationCompletedCount = 0

    func completeRequest(withSelectedCredential credential: ASPasswordCredential) {
        completedCredentials.append(credential)
    }

    func cancelRequest(withError error: Error) {
        cancelledErrors.append(error as NSError)
    }

    func completeExtensionConfigurationRequest() {
        extensionConfigurationCompletedCount += 1
    }
}

final class iOSAutoFillMockKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KeychainLookupQuery: Data] = [:]

    func save(_ request: KeychainWriteRequest) throws {
        lock.withLock {
            let key = KeychainLookupQuery(
                service: request.service,
                account: request.account,
                accessGroup: request.accessGroup
            )
            storage[key] = request.data
        }
    }

    func load(_ query: KeychainLookupQuery) throws -> Data? {
        lock.withLock { storage[query] }
    }

    func delete(_ query: KeychainLookupQuery) throws {
        lock.withLock { _ = storage.removeValue(forKey: query) }
    }
}

final class iOSAutoFillMockBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    var delayNanoseconds: UInt64 = 0
    private(set) var callCount = 0

    init(available: Bool = true, nextResult: Result<Void, BiometricAuthError> = .success(())) {
        self.available = available
        self.nextResult = nextResult
    }

    func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool {
        lock.withLock { available }
    }

    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {
        let (result, delay) = lock.withLock {
            callCount += 1
            return (nextResult, delayNanoseconds)
        }
        if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }
        try result.get()
    }
}

final class iOSAutoFillMockCredentialIdentityStore: CredentialIdentityStoreClient, @unchecked Sendable {
    private let lock = NSLock()
    var currentState: CredentialIdentityStoreState
    var storedIdentities: [ASPasswordCredentialIdentity] = []
    var replaceCalls: [[ASPasswordCredentialIdentity]] = []
    var removeAllCallCount = 0

    init(isEnabled: Bool = true) {
        self.currentState = CredentialIdentityStoreState(
            isEnabled: isEnabled,
            supportsIncrementalUpdates: false
        )
    }

    func state() async -> CredentialIdentityStoreState {
        lock.withLock { currentState }
    }

    func replaceCredentialIdentities(_ identities: [ASPasswordCredentialIdentity]) async throws {
        lock.withLock {
            replaceCalls.append(identities)
            storedIdentities = identities
        }
    }

    func removeAllCredentialIdentities() async throws {
        lock.withLock {
            removeAllCallCount += 1
            storedIdentities = []
        }
    }
}

final class iOSAutoFillMockVaultEngine: FfiVaultEngineProtocol, @unchecked Sendable {
    private let lockState = NSLock()
    var currentStatus: FfiVaultStatus = .locked
    var storedProfile: FfiVaultProfile?
    var storedLastSyncAtMs: Int64?
    var storedItems: [FfiVaultItem] = []
    var storedFolders: [FfiVaultFolder] = []
    var storedUserKey = Data(repeating: 0x44, count: 64)
    var storedSessionTokens: FfiSessionTokens?
    var expectedMasterPassword = "MasterPassword!2026"
    var nextItemNumber = 1

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lockState.lock()
        defer { lockState.unlock() }
        return try body()
    }

    func status() -> FfiVaultStatus { withLock { currentStatus } }

    func signIn(
        email: String,
        masterPassword: String,
        twoFactorCodeOpt: String?,
        twoFactorProviderOpt: FfiTwoFactorProvider?,
        remember: Bool
    ) throws -> FfiSignInOutcome {
        withLock {
            currentStatus = .unlocked
            expectedMasterPassword = masterPassword
            storedSessionTokens = FfiSessionTokens(
                accessToken: "access-1",
                tokenType: "Bearer",
                refreshToken: "refresh-1",
                twoFactorToken: nil
            )
            return .unlocked
        }
    }

    func unlockWithPassword(masterPassword: String) throws {
        try withLock {
            guard currentStatus != .signedOut else { throw FfiError.SignedOut }
            guard masterPassword == expectedMasterPassword else {
                throw FfiError.Auth(message: "Invalid master password")
            }
            currentStatus = .unlocked
        }
    }

    func unlockWithUserKey(bytes: Data) throws {
        try withLock {
            guard currentStatus != .signedOut else { throw FfiError.SignedOut }
            guard bytes == storedUserKey else {
                throw FfiError.Auth(message: "Invalid user key")
            }
            currentStatus = .unlocked
        }
    }

    func exportUserKeyForKeystore() throws -> Data {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            return storedUserKey
        }
    }

    func attachSession(tokens: FfiSessionTokens) throws {
        withLock { storedSessionTokens = tokens }
    }

    func exportSessionForKeystore() throws -> FfiSessionTokens? {
        withLock { storedSessionTokens }
    }

    func lock() throws {
        withLock { currentStatus = .locked }
    }

    func signOut() throws {
        withLock {
            currentStatus = .signedOut
            storedItems = []
            storedFolders = []
            storedSessionTokens = nil
        }
    }

    func sync() throws -> FfiSyncSummary {
        withLock {
            let nowMs: Int64 = 1_765_000_000_000
            storedLastSyncAtMs = nowMs
            return FfiSyncSummary(
                ciphers: UInt64(storedItems.count),
                folders: UInt64(storedFolders.count),
                collections: 0,
                syncedAtMs: nowMs
            )
        }
    }

    func lastSyncAtMs() throws -> Int64? { withLock { storedLastSyncAtMs } }
    func profile() throws -> FfiVaultProfile? { withLock { storedProfile } }
    func listItems() throws -> [FfiVaultItem] { withLock { storedItems.filter { $0.deletedDate == nil } } }
    func listDeletedItems() throws -> [FfiVaultItem] { withLock { storedItems.filter { $0.deletedDate != nil } } }
    func listAllItems() throws -> [FfiVaultItem] { withLock { storedItems } }

    func getItem(id: String) throws -> FfiVaultItem {
        try withLock {
            guard let item = storedItems.first(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            return item
        }
    }

    func listFolders() throws -> [FfiVaultFolder] { withLock { storedFolders } }

    func getFolder(id: String) throws -> FfiVaultFolder {
        try withLock {
            guard let folder = storedFolders.first(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            return folder
        }
    }

    func createItem(item: NewFfiVaultItem) throws -> FfiVaultItem {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            nextItemNumber += 1
            let created = FfiVaultItem(
                id: "created-\(nextItemNumber)",
                organizationId: item.organizationId,
                folderId: item.folderId,
                cipherType: item.cipherType,
                name: item.name,
                notes: item.notes,
                favorite: item.favorite,
                reprompt: item.reprompt,
                fields: item.fields,
                login: item.login,
                secureNote: item.secureNote,
                card: item.card,
                identity: item.identity,
                passwordHistory: [],
                collectionIds: [],
                revisionDate: nil,
                creationDate: nil,
                deletedDate: nil
            )
            storedItems.append(created)
            return created
        }
    }

    func updateItem(item: FfiVaultItem) throws -> FfiVaultItem {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            guard let index = storedItems.firstIndex(where: { $0.id == item.id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            storedItems[index] = item
            return item
        }
    }

    func softDeleteItem(id: String) throws {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            storedItems[index].deletedDate = "2026-12-05T01:00:00Z"
        }
    }

    func restoreItem(id: String) throws -> FfiVaultItem { throw FfiError.VaultLocked }
    func deleteItem(id: String) throws { throw FfiError.VaultLocked }
    func createFolder(name: String) throws -> FfiVaultFolder { throw FfiError.VaultLocked }

    func createPasskey(request: FfiCreatePasskeyRequest) throws -> FfiCreatePasskeyOutcome {
        throw FfiError.InvalidInput(message: "passkey not implemented in mock")
    }

    func assertPasskey(request: FfiAssertPasskeyRequest) throws -> FfiAssertPasskeyOutcome {
        throw FfiError.InvalidInput(message: "passkey not implemented in mock")
    }

    func listPasskeysForRp(rpId: String, allowCredentialIds: [Data]) throws -> [FfiVaultPasskeyEntry] {
        []
    }
}

private struct iOSAutoFillTestHarness {
    let store: VaultStore
    let engine: iOSAutoFillMockVaultEngine
    let biometrics: iOSAutoFillMockBiometricAuthenticator
    let credentialStore: iOSAutoFillMockCredentialIdentityStore
    let pasteboard: UIPasteboard
    let userDefaults: UserDefaults
    let defaultsSuiteName: String
    let tempDir: URL

    @MainActor
    static func make(
        prepopulateSignedInLocked: Bool = true,
        credentialStoreEnabled: Bool = false
    ) throws -> iOSAutoFillTestHarness {
        let suiteName = "io.damao.realcoffee.ios.autofill.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-ios-autofill-tests-\(UUID().uuidString)", isDirectory: true)
        let pasteboard = UIPasteboard.withUniqueName()
        let engine = iOSAutoFillMockVaultEngine()
        let keychainBackend = iOSAutoFillMockKeychainBackend()
        let biometrics = iOSAutoFillMockBiometricAuthenticator()
        let credentialStore = iOSAutoFillMockCredentialIdentityStore(isEnabled: credentialStoreEnabled)
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.ios.autofill.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let keychain = KeychainStore(service: environment.keychainService, backend: keychainBackend)
        if prepopulateSignedInLocked {
            engine.currentStatus = .locked
            try keychain.saveAccountMetadata(
                KeychainAccountMetadata(
                    baseUrl: "https://vault.example",
                    email: "alice@example.com",
                    deviceId: "device-1"
                )
            )
            try keychain.saveUserKey(engine.storedUserKey)
            try keychain.saveSessionTokens(
                FfiSessionTokens(
                    accessToken: "access-1",
                    tokenType: "Bearer",
                    refreshToken: "refresh-1",
                    twoFactorToken: nil
                )
            )
        } else {
            engine.currentStatus = .signedOut
        }
        let store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 30),
            userDefaults: defaults,
            engine: engine,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: credentialStore)
        )
        return iOSAutoFillTestHarness(
            store: store,
            engine: engine,
            biometrics: biometrics,
            credentialStore: credentialStore,
            pasteboard: pasteboard,
            userDefaults: defaults,
            defaultsSuiteName: suiteName,
            tempDir: tempDir
        )
    }

    @MainActor
    func cleanup() {
        store.clipboardService.cancelScheduledClear()
        UIPasteboard.remove(withName: pasteboard.name)
        userDefaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }
}

private func makeiOSAutoFillLogin(
    id: String,
    name: String,
    username: String? = "octocat",
    password: String? = "Secret!123",
    totp: String? = nil,
    uris: [(String?, UInt8?)] = [],
    favorite: Bool = false,
    reprompt: UInt8? = nil
) -> FfiVaultItem {
    FfiVaultItem(
        id: id,
        organizationId: nil,
        folderId: nil,
        cipherType: .login,
        name: name,
        notes: nil,
        favorite: favorite,
        reprompt: reprompt,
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
        deletedDate: nil
    )
}

@Suite
struct iOSAutoFillExtensionTests {
    @Test
    @MainActor
    func provideCredentialWithoutUserInteractionRejectsWhenLockedOrSignedOut() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeiOSAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                username: "octocat",
                password: "TopSecretPassword",
                uris: [("https://github.com", nil)]
            ),
        ]

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        let identity = ASPasswordCredentialIdentity(
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "github.com", type: .domain),
            user: "octocat",
            recordIdentifier: "gh-1"
        )
        let request = ASPasswordCredentialRequest(credentialIdentity: identity)

        controller.provideCredentialWithoutUserInteraction(for: request)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.count == 1)
        #expect(responder.cancelledErrors.first?.domain == ASExtensionErrorDomain)
        #expect(responder.cancelledErrors.first?.code == ASExtensionError.userInteractionRequired.rawValue)

        try await harness.store.bootstrap()
        #expect(harness.store.status == .locked)
        controller.provideCredentialWithoutUserInteraction(for: request)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.count == 2)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)
    }

    @Test
    @MainActor
    func provideCredentialWithoutUserInteractionHandlesMatchRepromptAndMissing() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let totpUri = "otpauth://totp/GitHub:octocat?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&algorithm=SHA1&digits=8&period=30"
        harness.engine.storedItems = [
            makeiOSAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                username: "octocat",
                password: "TopSecretPassword",
                totp: totpUri,
                uris: [("https://github.com", nil)]
            ),
            makeiOSAutoFillLogin(
                id: "reprompt-1",
                name: "Bank",
                username: "alice",
                password: "BankPassword",
                uris: [("https://bank.example", nil)],
                reprompt: 1
            ),
        ]

        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        #expect(harness.store.status == .unlocked)

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        let ghRequest = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "github.com", type: .domain),
                user: "octocat",
                recordIdentifier: "gh-1"
            )
        )
        controller.provideCredentialWithoutUserInteraction(for: ghRequest)

        #expect(responder.cancelledErrors.isEmpty)
        #expect(responder.completedCredentials.count == 1)
        #expect(responder.completedCredentials.first?.user == "octocat")
        #expect(responder.completedCredentials.first?.password == "TopSecretPassword")
        let copiedTotp = harness.pasteboard.string
        #expect(copiedTotp != nil && !copiedTotp!.isEmpty)
        #expect(harness.store.frecency["gh-1"]?.useCount == 1)

        let repromptRequest = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain),
                user: "alice",
                recordIdentifier: "reprompt-1"
            )
        )
        controller.provideCredentialWithoutUserInteraction(for: repromptRequest)
        #expect(responder.completedCredentials.count == 1)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)

        let missingRequest = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "missing.example", type: .domain),
                user: "nobody",
                recordIdentifier: "does-not-exist"
            )
        )
        controller.provideCredentialWithoutUserInteraction(for: missingRequest)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.credentialIdentityNotFound.rawValue)
    }

    @Test
    @MainActor
    func prepareCredentialListTriggersAutoFaceIdMatchesHttpsAndIosAppUrisAndFiltersSearch() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeiOSAutoFillLogin(
                id: "base",
                name: "GitHub Main",
                username: "octocat",
                password: "pw1",
                uris: [("https://github.com", 0)]
            ),
            makeiOSAutoFillLogin(
                id: "exact",
                name: "Gist Exact",
                username: "gistuser",
                password: "pw2",
                uris: [("https://gist.github.com/login", 3)]
            ),
            makeiOSAutoFillLogin(
                id: "iosapp",
                name: "Mobile Banking",
                username: "mobileuser",
                password: "pw3",
                uris: [("iosapp://com.example.mobilebank", nil)]
            ),
            makeiOSAutoFillLogin(
                id: "other",
                name: "GitLab",
                username: "tanuki",
                password: "pw4",
                uris: [("https://gitlab.com", 0)]
            ),
        ]

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()
        #expect(controller.children.count == 1)

        controller.prepareCredentialList(for: [
            ASCredentialServiceIdentifier(identifier: "https://gist.github.com/login", type: .URL),
            ASCredentialServiceIdentifier(identifier: "github.com", type: .domain),
        ])
        await controller.prepareTask?.value

        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .unlocked)
        #expect(viewModel.matchedItems.map(\.id) == ["exact", "base"])
        #expect(Set(viewModel.otherItems.map(\.id)) == ["iosapp", "other"])

        viewModel.searchQuery = "gitlab"
        #expect(viewModel.searchResultItems.map(\.id) == ["other"])

        viewModel.searchQuery = ""
        #expect(viewModel.searchResultItems.count == 4)

        await viewModel.prepare(
            serviceIdentifiers: [
                ASCredentialServiceIdentifier(identifier: "iosapp://com.example.mobilebank", type: .URL),
            ],
            requestedRecordId: nil,
            responder: responder
        )
        #expect(viewModel.matchedItems.map(\.id) == ["iosapp"])

        if #available(iOS 26.2, *) {
            await viewModel.prepare(
                serviceIdentifiers: [
                    ASCredentialServiceIdentifier(identifier: "com.example.mobilebank", type: .app),
                ],
                requestedRecordId: nil,
                responder: responder
            )
            #expect(viewModel.matchedItems.map(\.id) == ["iosapp"])
        }
    }

    @Test
    @MainActor
    func cancelledFaceIdFallsBackToMasterPasswordAndTotpCopyRespectsPreference() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.biometrics.nextResult = .failure(.cancelled)
        let login = makeiOSAutoFillLogin(
            id: "alpha",
            name: "Alpha",
            username: "user1",
            password: "AlphaPassword",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://alpha.example", nil)]
        )
        harness.engine.storedItems = [login]
        harness.store.autoCopyTotp = false

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "alpha.example", type: .domain)],
            requestedRecordId: nil,
            responder: responder
        )

        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .locked)
        #expect(viewModel.errorMessage == nil)

        viewModel.masterPassword = "WrongPassword"
        await viewModel.unlockWithPassword(responder: responder)
        #expect(harness.store.status == .locked)
        #expect(viewModel.errorMessage == "Invalid master password")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.unlockWithPassword(responder: responder)
        #expect(harness.store.status == .unlocked)
        #expect(viewModel.masterPassword.isEmpty)
        #expect(viewModel.matchedItems.map(\.id) == ["alpha"])

        viewModel.select(login, responder: responder)
        #expect(responder.completedCredentials.count == 1)
        #expect(responder.completedCredentials.first?.user == "user1")
        #expect(responder.completedCredentials.first?.password == "AlphaPassword")
        #expect(harness.pasteboard.string == nil)
    }

    @Test
    @MainActor
    func prepareInterfaceToProvideCredentialAndExtensionConfigurationAndTaskCancellation() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let login = makeiOSAutoFillLogin(
            id: "quick-1",
            name: "Quick Site",
            username: "quickuser",
            password: "QuickPassword",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://quick.example", nil)]
        )
        harness.engine.storedItems = [login]

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()
        #expect(controller.children.count == 1)

        let request = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "quick.example", type: .domain),
                user: "quickuser",
                recordIdentifier: "quick-1"
            )
        )

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value

        #expect(harness.store.status == .unlocked)
        #expect(responder.completedCredentials.count == 1)
        #expect(responder.completedCredentials.first?.user == "quickuser")
        #expect(responder.completedCredentials.first?.password == "QuickPassword")
        #expect(harness.pasteboard.string != nil)

        controller.prepareInterfaceForExtensionConfiguration()
        #expect(responder.extensionConfigurationCompletedCount == 1)

        try await harness.store.lock()
        harness.biometrics.delayNanoseconds = 5_000_000_000
        controller.prepareCredentialList(for: [])
        let pendingTask = controller.prepareTask
        #expect(pendingTask != nil)
        controller.viewDidDisappear(false)
        #expect(pendingTask?.isCancelled == true)
        #expect(controller.prepareTask == nil)
    }

    @Test
    @MainActor
    func vaultStoreSyncsAndClearsCredentialIdentitiesAcrossLifecycle() async throws {
        let harness = try iOSAutoFillTestHarness.make(
            prepopulateSignedInLocked: false,
            credentialStoreEnabled: true
        )
        defer { harness.cleanup() }

        harness.engine.storedItems = [
            makeiOSAutoFillLogin(
                id: "login-1",
                name: "GitHub",
                username: "octocat",
                password: "pw1",
                uris: [("https://github.com", nil)]
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(harness.credentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        let replaceCountAfterSignIn = harness.credentialStore.replaceCalls.count
        try await harness.store.lock()
        #expect(harness.credentialStore.removeAllCallCount == 0)
        #expect(harness.credentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        _ = try await harness.store.sync()
        #expect(harness.credentialStore.replaceCalls.count == replaceCountAfterSignIn)

        try await harness.store.unlockWithBiometrics()
        #expect(harness.credentialStore.replaceCalls.count == replaceCountAfterSignIn + 1)

        let created = try await harness.store.createItem(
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
        #expect(Set(harness.credentialStore.storedIdentities.compactMap(\.recordIdentifier)) == ["login-1", created.id])

        try await harness.store.softDeleteItem(id: created.id)
        #expect(harness.credentialStore.storedIdentities.map(\.recordIdentifier) == ["login-1"])

        try await harness.store.signOut()
        #expect(harness.credentialStore.removeAllCallCount == 1)
        #expect(harness.credentialStore.storedIdentities.isEmpty)
    }

    @Test
    func embeddedAutoFillExtensionInfoPlistConfiguresCredentialProviderAttributes() throws {
        let plugInsURL = try #require(Bundle.main.builtInPlugInsURL)
        let appexURL = plugInsURL.appendingPathComponent("RealCoffeeiOSAutoFill.appex", isDirectory: true)
        let infoPlistURL = appexURL.appendingPathComponent("Info.plist", isDirectory: false)
        let data = try Data(contentsOf: infoPlistURL)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let nsExtension = try #require(plist["NSExtension"] as? [String: Any])
        let attributes = try #require(nsExtension["NSExtensionAttributes"] as? [String: Any])
        let capabilities = try #require(
            attributes["ASCredentialProviderExtensionCapabilities"] as? [String: Any]
        )
        #expect(capabilities["ProvidesPasswords"] as? Bool == true)
        #expect(capabilities["ShowsConfigurationUI"] == nil)
        #expect(attributes["ASCredentialProviderExtensionShowsConfigurationUI"] as? Bool == false)
    }
}
