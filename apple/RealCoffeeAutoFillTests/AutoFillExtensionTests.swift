import AppKit
import AuthenticationServices
import Foundation
import RealCoffeeKit
import Testing

@MainActor
final class MockExtensionResponder: CredentialProviderExtensionResponding {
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

final class AutoFillMockKeychainBackend: KeychainBackend, @unchecked Sendable {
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

final class AutoFillMockBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    private(set) var callCount = 0

    init(available: Bool = true, nextResult: Result<Void, BiometricAuthError> = .success(())) {
        self.available = available
        self.nextResult = nextResult
    }

    func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool {
        lock.withLock { available }
    }

    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {
        let result = lock.withLock {
            callCount += 1
            return nextResult
        }
        try result.get()
    }
}

final class AutoFillMockVaultEngine: FfiVaultEngineProtocol, @unchecked Sendable {
    private let lockState = NSLock()
    var currentStatus: FfiVaultStatus = .locked
    var storedProfile: FfiVaultProfile?
    var storedLastSyncAtMs: Int64?
    var storedItems: [FfiVaultItem] = []
    var storedFolders: [FfiVaultFolder] = []
    var storedUserKey = Data(repeating: 0x44, count: 64)
    var storedSessionTokens: FfiSessionTokens?
    var expectedMasterPassword = "MasterPassword!2026"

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
        }
    }

    func sync() throws -> FfiSyncSummary {
        FfiSyncSummary(ciphers: 0, folders: 0, collections: 0, syncedAtMs: 0)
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
    func createItem(item: NewFfiVaultItem) throws -> FfiVaultItem { throw FfiError.VaultLocked }
    func updateItem(item: FfiVaultItem) throws -> FfiVaultItem { throw FfiError.VaultLocked }
    func softDeleteItem(id: String) throws { throw FfiError.VaultLocked }
    func restoreItem(id: String) throws -> FfiVaultItem { throw FfiError.VaultLocked }
    func deleteItem(id: String) throws { throw FfiError.VaultLocked }
    func createFolder(name: String) throws -> FfiVaultFolder { throw FfiError.VaultLocked }
}

private struct AutoFillTestHarness {
    let store: VaultStore
    let engine: AutoFillMockVaultEngine
    let biometrics: AutoFillMockBiometricAuthenticator
    let pasteboard: NSPasteboard
    let tempDir: URL

    @MainActor
    static func make(prepopulateSignedInLocked: Bool = true) throws -> AutoFillTestHarness {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-autofill-tests-\(UUID().uuidString)", isDirectory: true)
        let pasteboard = NSPasteboard(name: .init(rawValue: "io.damao.realcoffee.autofill.\(UUID().uuidString)"))
        let engine = AutoFillMockVaultEngine()
        let keychainBackend = AutoFillMockKeychainBackend()
        let biometrics = AutoFillMockBiometricAuthenticator()
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.autofill.test",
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
            clipboardService: ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 0),
            engine: engine,
            engineFactory: { _, _, _, _ in engine }
        )
        return AutoFillTestHarness(
            store: store,
            engine: engine,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir
        )
    }

    func cleanup() {
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: tempDir)
    }
}

private func makeAutoFillLogin(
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
struct AutoFillExtensionTests {
    @Test
    @MainActor
    func provideCredentialWithoutUserInteractionRejectsWhenLockedOrSignedOut() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                username: "octocat",
                password: "TopSecretPassword",
                uris: [("https://github.com", nil)]
            ),
        ]

        let responder = MockExtensionResponder()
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
    func provideCredentialWithoutUserInteractionCompletesWhenUnlockedAndCopiesTotp() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let totpUri = "otpauth://totp/GitHub:octocat?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&algorithm=SHA1&digits=8&period=30"
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                username: "octocat",
                password: "TopSecretPassword",
                totp: totpUri,
                uris: [("https://github.com", nil)]
            ),
            makeAutoFillLogin(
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

        let responder = MockExtensionResponder()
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
        let copiedTotp = harness.pasteboard.string(forType: .string)
        #expect(copiedTotp != nil && !copiedTotp!.isEmpty)
        #expect(Set(harness.pasteboard.types ?? []).contains(.concealed))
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
    func prepareCredentialListAutoUnlocksWithBiometricsAndRanksMatchesViaRcCore() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "base",
                name: "GitHub Main",
                username: "octocat",
                password: "pw1",
                uris: [("https://github.com", 0)]
            ),
            makeAutoFillLogin(
                id: "exact",
                name: "Gist Exact",
                username: "gistuser",
                password: "pw2",
                uris: [("https://gist.github.com/login", 3)]
            ),
            makeAutoFillLogin(
                id: "other",
                name: "GitLab",
                username: "tanuki",
                password: "pw3",
                uris: [("https://gitlab.com", 0)]
            ),
        ]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        await viewModel.prepare(
            serviceIdentifiers: [
                ASCredentialServiceIdentifier(identifier: "https://gist.github.com/login", type: .URL),
                ASCredentialServiceIdentifier(identifier: "github.com", type: .domain),
            ],
            requestedRecordId: nil,
            responder: responder
        )

        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .unlocked)
        #expect(viewModel.matchedItems.map(\.id) == ["exact", "base"])
        #expect(viewModel.otherItems.map(\.id) == ["other"])

        viewModel.searchQuery = "gitlab"
        #expect(viewModel.searchResultItems.map(\.id) == ["other"])
    }

    @Test
    @MainActor
    func cancelledBiometricsFallsBackToMasterPasswordAndTotpCopyRespectsPreference() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.biometrics.nextResult = .failure(.cancelled)
        let login = makeAutoFillLogin(
            id: "alpha",
            name: "Alpha",
            username: "user1",
            password: "AlphaPassword",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://alpha.example", nil)]
        )
        harness.engine.storedItems = [login]
        harness.store.autoCopyTotp = false

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "alpha.example", type: .domain)],
            requestedRecordId: nil,
            responder: responder
        )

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
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    func prepareInterfaceToProvideCredentialAutoCompletesSelectedIdentityAfterUnlock() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let login = makeAutoFillLogin(
            id: "quick-1",
            name: "Quick Site",
            username: "quickuser",
            password: "QuickPassword",
            uris: [("https://quick.example", nil)]
        )
        harness.engine.storedItems = [login]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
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
    }

    @Test
    @MainActor
    func emptyServiceIdentifiersSignedOutCancelAndExtensionConfigWorkCleanly() async throws {
        let lockedHarness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { lockedHarness.cleanup() }
        lockedHarness.engine.storedItems = [
            makeAutoFillLogin(id: "a", name: "Alpha", uris: [("https://alpha.example", nil)], favorite: false),
            makeAutoFillLogin(id: "b", name: "Beta", uris: [("https://beta.example", nil)], favorite: true),
        ]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: lockedHarness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        _ = controller.view

        controller.prepareCredentialList(for: [])
        await controller.prepareTask?.value
        #expect(lockedHarness.store.status == .unlocked)
        #expect(viewModel.matchedItems.isEmpty)
        #expect(viewModel.otherItems.map(\.id) == ["b", "a"])

        viewModel.cancel(responder: responder)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userCanceled.rawValue)

        controller.prepareInterfaceForExtensionConfiguration()
        #expect(responder.extensionConfigurationCompletedCount == 1)

        let signedOutHarness = try AutoFillTestHarness.make(prepopulateSignedInLocked: false)
        defer { signedOutHarness.cleanup() }
        let signedOutResponder = MockExtensionResponder()
        let signedOutVm = AutoFillViewModel(store: signedOutHarness.store)
        await signedOutVm.prepare(serviceIdentifiers: [], requestedRecordId: nil, responder: signedOutResponder)
        #expect(signedOutHarness.store.status == .signedOut)
        #expect(signedOutVm.matchedItems.isEmpty)
        #expect(signedOutVm.otherItems.isEmpty)

        signedOutVm.masterPassword = ""
        await signedOutVm.unlockWithPassword(responder: signedOutResponder)
        #expect(signedOutVm.errorMessage == "Enter your master password.")
    }

    @Test
    func embeddedAutoFillExtensionInfoPlistConfiguresCredentialProviderAttributes() throws {
        let plugInsURL = try #require(Bundle.main.builtInPlugInsURL)
        let appexURL = plugInsURL.appendingPathComponent("RealCoffeeAutoFill.appex", isDirectory: true)
        let infoPlistURL = appexURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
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
