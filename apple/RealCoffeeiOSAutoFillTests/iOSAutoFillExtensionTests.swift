import AuthenticationServices
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import RealCoffeeKit
import Testing
import UIKit

@MainActor
final class MockiOSExtensionResponder: CredentialProviderExtensionResponding {
    private(set) var completedCredentials: [ASPasswordCredential] = []
    private(set) var completedPasskeyAssertions: [ASPasskeyAssertionCredential] = []
    private(set) var completedPasskeyRegistrations: [ASPasskeyRegistrationCredential] = []
    private(set) var completedOneTimeCodes: [String] = []
    private(set) var cancelledErrors: [NSError] = []
    private(set) var extensionConfigurationCompletedCount = 0

    func completeRequest(withSelectedCredential credential: ASPasswordCredential) {
        completedCredentials.append(credential)
    }

    func completeAssertionRequest(using credential: ASPasskeyAssertionCredential) {
        completedPasskeyAssertions.append(credential)
    }

    func completeRegistrationRequest(using credential: ASPasskeyRegistrationCredential) {
        completedPasskeyRegistrations.append(credential)
    }

    @available(iOS 18.0, *)
    func completeOneTimeCodeRequest(using credential: ASOneTimeCodeCredential) {
        completedOneTimeCodes.append(credential.code)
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

    var authenticationGate: (@Sendable () throws -> Void)?
    private var recordedBiometryOnlyReadReasons: [String] = []

    var biometryOnlyReadReasons: [String] {
        lock.withLock { recordedBiometryOnlyReadReasons }
    }

    func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        try authenticationGate?()
        return try load(query)
    }

    func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        lock.withLock { recordedBiometryOnlyReadReasons.append(reason) }
        try authenticationGate?()
        return try load(query)
    }
}

final class iOSAutoFillMockBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    var delayNanoseconds: UInt64 = 0
    var authenticateGate: iOSAutoFillCallGate?
    private(set) var callCount = 0
    private(set) var authenticateCallCount = 0

    init(available: Bool = true, nextResult: Result<Void, BiometricAuthError> = .success(())) {
        self.available = available
        self.nextResult = nextResult
    }

    func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool {
        lock.withLock { available }
    }

    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {
        let (result, delay, gate) = lock.withLock {
            authenticateCallCount += 1
            return (nextResult, delayNanoseconds, authenticateGate)
        }
        if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }
        await gate?.passAsync()
        try result.get()
    }

    func gateKeychainRead() throws {
        let (result, delay) = lock.withLock {
            callCount += 1
            return (nextResult, delayNanoseconds)
        }
        if delay > 0 {
            Thread.sleep(forTimeInterval: Double(min(delay, 200_000_000)) / 1_000_000_000)
        }
        switch result {
        case .success:
            return
        case .failure(.cancelled), .failure(.userFallback):
            throw KeychainStoreError.osStatus(errSecUserCanceled)
        case .failure(.failed):
            throw KeychainStoreError.osStatus(errSecAuthFailed)
        case .failure(.unavailable):
            throw KeychainStoreError.osStatus(errSecNotAvailable)
        }
    }

    func attach(to backend: iOSAutoFillMockKeychainBackend) {
        backend.authenticationGate = { [self] in try gateKeychainRead() }
    }
}

final class iOSAutoFillMockCredentialIdentityStore: CredentialIdentityStoreClient, @unchecked Sendable {
    private let lock = NSLock()
    var currentState: CredentialIdentityStoreState
    var storedIdentities: [any ASCredentialIdentity] = []
    var replaceCalls: [[any ASCredentialIdentity]] = []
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

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {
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

final class iOSAutoFillCallGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var entered = 0

    func pass() {
        condition.lock()
        defer { condition.unlock() }
        entered += 1
        condition.broadcast()
        while !isOpen {
            condition.wait()
        }
    }

    func passAsync() async {
        condition.withLock {
            entered += 1
            condition.broadcast()
        }
        while !condition.withLock({ isOpen }) {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func open() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }

    @MainActor
    func waitUntilEntered() async throws {
        for _ in 0..<2000 {
            if condition.withLock({ entered }) > 0 {
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw POSIXError(.ETIMEDOUT)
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
    private(set) var verifyMasterPasswordCallCount = 0
    private(set) var lastAssertPasskeyRequest: FfiAssertPasskeyRequest?
    var profileGate: iOSAutoFillCallGate?
    var unlockGate: iOSAutoFillCallGate?
    var verifyGate: iOSAutoFillCallGate?
    var assertPasskeyGate: iOSAutoFillCallGate?

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lockState.lock()
        defer { lockState.unlock() }
        return try body()
    }

    func sessionEpoch() throws -> UInt64 { 0 }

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

    func verifyMasterPassword(masterPassword: String) throws {
        let gate = withLock {
            verifyMasterPasswordCallCount += 1
            return verifyGate
        }
        gate?.pass()
        try withLock {
            switch currentStatus {
            case .signedOut:
                throw FfiError.SignedOut
            case .locked:
                throw FfiError.VaultLocked
            case .unlocked:
                guard masterPassword == expectedMasterPassword else {
                    throw FfiError.Auth(message: "Invalid master password")
                }
            }
        }
    }

    private(set) var unlockWithUserKeyCallCount = 0

    func unlockWithUserKey(bytes: Data) throws {
        let gate = withLock {
            unlockWithUserKeyCallCount += 1
            return unlockGate
        }
        gate?.pass()
        try withLock {
            guard currentStatus != .signedOut else { throw FfiError.SignedOut }
            guard bytes == storedUserKey else {
                throw FfiError.Auth(message: "Invalid user key")
            }
            currentStatus = .unlocked
        }
    }

    private(set) var exportUserKeyForKeystoreCallCount = 0

    func exportUserKeyForKeystore() throws -> Data {
        try withLock {
            exportUserKeyForKeystoreCallCount += 1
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

    var refreshGate: iOSAutoFillCallGate?
    var refreshedItems: [FfiVaultItem]?
    var refreshFailure: FfiError?
    private(set) var refreshCallCount = 0

    func syncIfChanged() throws -> FfiSyncIfChangedOutcome {
        let gate = withLock {
            refreshCallCount += 1
            return refreshGate
        }
        gate?.pass()
        return try withLock {
            if let refreshFailure {
                throw refreshFailure
            }
            guard let refreshedItems else {
                return .unchanged(checkedAtMs: 0)
            }
            storedItems = refreshedItems
            return .synced(
                summary: FfiSyncSummary(
                    ciphers: UInt64(refreshedItems.count),
                    folders: 0,
                    collections: 0,
                    syncedAtMs: 0
                )
            )
        }
    }

    func lastSyncAtMs() throws -> Int64? { withLock { storedLastSyncAtMs } }
    func profile() throws -> FfiVaultProfile? {
        let gate = withLock { profileGate }
        gate?.pass()
        return withLock { storedProfile }
    }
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

    func sshPrivateKey(id: String, expectedEpoch: UInt64?) throws -> String? { nil }

    func listFolders() throws -> [FfiVaultFolder] { withLock { storedFolders } }

    func getFolder(id: String) throws -> FfiVaultFolder {
        try withLock {
            guard let folder = storedFolders.first(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            return folder
        }
    }

    func createItem(item: NewFfiVaultItem, expectedEpoch: UInt64?) throws -> FfiVaultItem {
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
                sshKey: nil,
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

    func updateItem(item: FfiVaultItem, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            guard let index = storedItems.firstIndex(where: { $0.id == item.id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            storedItems[index] = item
            return item
        }
    }

    func softDeleteItem(id: String, expectedEpoch: UInt64?) throws {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            storedItems[index].deletedDate = "2026-12-05T01:00:00Z"
        }
    }

    func restoreItem(id: String, expectedEpoch: UInt64?) throws -> FfiVaultItem { throw FfiError.VaultLocked }
    func deleteItem(id: String, expectedEpoch: UInt64?) throws { throw FfiError.VaultLocked }
    func createFolder(name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder { throw FfiError.VaultLocked }
    func renameFolder(folder: FfiVaultFolder, name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder { throw FfiError.VaultLocked }
    func deleteFolder(folder: FfiVaultFolder, expectedEpoch: UInt64?) throws { throw FfiError.VaultLocked }

    func createPasskey(request: FfiCreatePasskeyRequest, expectedEpoch: UInt64?) throws -> FfiCreatePasskeyOutcome {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            if !request.excludeCredentialIds.isEmpty {
                let excluded = try RealCoffeeCore.findMatchingPasskeys(
                    storedItems,
                    rpId: request.rpId,
                    allowCredentialIds: request.excludeCredentialIds
                )
                if !excluded.isEmpty {
                    throw FfiError.Conflict(message: "passkey already exists for excluded credential")
                }
            }
            var effectiveRequest = request
            if effectiveRequest.creationDate == nil {
                effectiveRequest.creationDate = Date.now.ISO8601Format()
            }
            let result = try RealCoffeeCore.createPasskeyCredential(effectiveRequest)
            if let targetItemId = effectiveRequest.targetItemId {
                guard let idx = storedItems.firstIndex(where: { $0.id == targetItemId && $0.deletedDate == nil }) else {
                    throw FfiError.NotFound(message: "missing item \(targetItemId)")
                }
                guard storedItems[idx].cipherType == .login else {
                    throw FfiError.InvalidInput(message: "passkeys require a login item")
                }
                var updated = storedItems[idx]
                var login = updated.login ?? FfiVaultLogin(
                    username: nil,
                    password: nil,
                    totp: nil,
                    uris: [],
                    passwordRevisionDate: nil,
                    fido2Credentials: []
                )
                if (login.username?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
                   !effectiveRequest.userName.isEmpty {
                    login.username = effectiveRequest.userName
                }
                login.fido2Credentials.append(result.credential)
                updated.login = login
                storedItems[idx] = updated
                return FfiCreatePasskeyOutcome(item: updated, response: result)
            }

            nextItemNumber += 1
            let resolvedName = [
                effectiveRequest.itemName,
                effectiveRequest.rpName,
                effectiveRequest.rpId,
            ]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? effectiveRequest.rpId
            let created = FfiVaultItem(
                id: "created-\(nextItemNumber)",
                organizationId: nil,
                folderId: nil,
                cipherType: .login,
                name: resolvedName,
                notes: nil,
                favorite: false,
                reprompt: nil,
                fields: [],
                login: FfiVaultLogin(
                    username: effectiveRequest.userName.isEmpty ? nil : effectiveRequest.userName,
                    password: nil,
                    totp: nil,
                    uris: [FfiVaultLoginUri(uri: "https://\(effectiveRequest.rpId)", matchType: nil)],
                    passwordRevisionDate: nil,
                    fido2Credentials: [result.credential]
                ),
                secureNote: nil,
                card: nil,
                identity: nil,
                sshKey: nil,
                passwordHistory: [],
                collectionIds: [],
                revisionDate: "2026-12-05T00:00:00Z",
                creationDate: "2026-12-05T00:00:00Z",
                deletedDate: nil
            )
            storedItems.append(created)
            return FfiCreatePasskeyOutcome(item: created, response: result)
        }
    }

    func assertPasskey(request: FfiAssertPasskeyRequest, expectedEpoch: UInt64?) throws -> FfiAssertPasskeyOutcome {
        let gate = withLock { assertPasskeyGate }
        gate?.pass()
        return try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            lastAssertPasskeyRequest = request
            let allowIds = request.credentialId.map { [$0] } ?? []
            let candidates = try RealCoffeeCore.findMatchingPasskeys(
                storedItems,
                rpId: request.rpId,
                allowCredentialIds: allowIds
            ).filter { entry in
                if let itemId = request.itemId {
                    return entry.itemId == itemId
                }
                return true
            }
            guard let chosen = candidates.first else {
                throw FfiError.NotFound(message: "matching passkey not found")
            }
            if request.credentialId == nil && candidates.count > 1 {
                throw FfiError.InvalidInput(message: "credential_id is required when multiple passkeys match")
            }
            let result = try RealCoffeeCore.assertPasskeyCredential(chosen.credential, request: request)
            guard let itemIdx = storedItems.firstIndex(where: { $0.id == chosen.itemId }) else {
                throw FfiError.NotFound(message: "missing item \(chosen.itemId)")
            }
            if result.counterUpdated {
                storedItems[itemIdx].login?.fido2Credentials[Int(chosen.credentialIndex)] = result.credential
            }
            return FfiAssertPasskeyOutcome(item: storedItems[itemIdx], response: result)
        }
    }

    func listPasskeysForRp(rpId: String, allowCredentialIds: [Data]) throws -> [FfiVaultPasskeyEntry] {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            return try RealCoffeeCore.findMatchingPasskeys(
                storedItems,
                rpId: rpId,
                allowCredentialIds: allowCredentialIds
            )
        }
    }
}

private struct iOSAutoFillTestHarness {
    let store: VaultStore
    let engine: iOSAutoFillMockVaultEngine
    let biometrics: iOSAutoFillMockBiometricAuthenticator
    let keychainBackend: iOSAutoFillMockKeychainBackend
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
            defaults.set("1:0", forKey: "realcoffee.biometricKeyPolicySignature")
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
        biometrics.attach(to: keychainBackend)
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
            keychainBackend: keychainBackend,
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
        sshKey: nil,
        passwordHistory: [],
        collectionIds: [],
        revisionDate: nil,
        creationDate: nil,
        deletedDate: nil
    )
}

enum iOSAutoFillPreparationSuspension: Sendable {
    case beforeStart
    case bootstrap
    case biometricUnlock
}

enum iOSAutoFillPreparationInterruption: Sendable {
    case teardown
    case userCancel
    case none
}

private struct iOSAutoFillPasskeyAssertionFixture {
    let item: FfiVaultItem
    let request: ASPasskeyCredentialRequest
}

private func makeiOSAutoFillPasskeyAssertionFixture() throws -> iOSAutoFillPasskeyAssertionFixture {
    let seedClientData = Data(#"{"type":"webauthn.create","challenge":"aW9zLXRlYXJkb3du","origin":"https://github.com","crossOrigin":false}"#.utf8)
    let created = try RealCoffeeCore.createPasskeyCredential(
        FfiCreatePasskeyRequest(
            rpId: "github.com",
            rpName: "GitHub",
            userHandle: Data("user-octocat".utf8),
            userName: "octocat",
            userDisplayName: nil,
            clientData: .json(clientDataJson: seedClientData),
            pubKeyCredParams: [-7],
            discoverable: true,
            userVerified: true,
            creationDate: "2026-12-05T00:00:00Z",
            targetItemId: nil,
            itemName: "GitHub",
            excludeCredentialIds: []
        )
    )
    var item = makeiOSAutoFillLogin(id: "gh-1", name: "GitHub", username: "octocat", uris: [("https://github.com", nil)])
    item.login?.fido2Credentials = [created.credential]
    let clientDataJson = Data(#"{"type":"webauthn.get","challenge":"aW9zLXRlYXJkb3duLWdldA","origin":"https://github.com","crossOrigin":false}"#.utf8)
    let request = ASPasskeyCredentialRequest(
        credentialIdentity: ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "github.com",
            userName: "octocat",
            credentialID: created.credentialIdRaw,
            userHandle: Data("user-octocat".utf8),
            recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: "gh-1",
                credentialIdRaw: created.credentialIdRaw
            )
        ),
        clientDataHash: Data(SHA256.hash(data: clientDataJson)),
        userVerificationPreference: .preferred,
        supportedAlgorithms: [ASCOSEAlgorithmIdentifier]()
    )
    return iOSAutoFillPasskeyAssertionFixture(item: item, request: request)
}

@Suite
struct iOSAutoFillExtensionTests {
    @Test
    @MainActor
    func misconfiguredAppGroupFailsEveryRequestWithAnErrorResult() async throws {
        let live = VaultStore.liveOrUnavailable(storageFallback: .forbidden)
        let failure = try #require(live.configurationFailure)
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: live.store, configurationFailure: failure)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        let identity = ASPasswordCredentialIdentity(
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "github.com", type: .domain),
            user: "octocat",
            recordIdentifier: "gh-1"
        )
        controller.provideCredentialWithoutUserInteraction(
            for: ASPasswordCredentialRequest(credentialIdentity: identity)
        )
        controller.prepareCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)]
        )
        await controller.prepareTask?.value

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.count == 2)
        for error in responder.cancelledErrors {
            #expect(error.domain == ASExtensionErrorDomain)
            #expect(error.code == ASExtensionError.failed.rawValue)
            #expect(error.localizedDescription == failure)
        }
        #expect(viewModel.errorMessage == failure)
        #expect(live.store.status == .signedOut)
    }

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

        await viewModel.select(login, responder: responder)?.value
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
    func aLockedStoreAsksFaceIDAndTakesNoKeyFromAnotherProcessOniOS() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeiOSAutoFillLogin(
                id: "quick-1",
                name: "Quick Site",
                username: "quickuser",
                password: "QuickPassword",
                uris: [("https://quick.example", nil)]
            ),
        ]
        harness.biometrics.nextResult = .failure(.cancelled)
        let responder = MockiOSExtensionResponder()
        let controller = CredentialProviderViewController(
            viewModel: AutoFillViewModel(store: harness.store),
            responder: responder
        )

        controller.prepareInterfaceToProvideCredential(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "quick.example", type: .domain),
                    user: "quickuser",
                    recordIdentifier: "quick-1"
                )
            )
        )
        await controller.prepareTask?.value

        #expect(harness.biometrics.callCount == 1)
        #expect(harness.engine.unlockWithUserKeyCallCount == 0)
        #expect(harness.store.status == .locked)
        #expect(harness.engine.status() == .locked)
        #expect(responder.completedCredentials.isEmpty)
    }

    @Test
    @MainActor
    func aFaceIDUnlockTakesNoKeyOutForAnotherProcessOniOS() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeiOSAutoFillLogin(
                id: "quick-1",
                name: "Quick Site",
                username: "quickuser",
                password: "QuickPassword",
                uris: [("https://quick.example", nil)]
            ),
        ]
        let responder = MockiOSExtensionResponder()
        let controller = CredentialProviderViewController(
            viewModel: AutoFillViewModel(store: harness.store),
            responder: responder
        )

        controller.prepareInterfaceToProvideCredential(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "quick.example", type: .domain),
                    user: "quickuser",
                    recordIdentifier: "quick-1"
                )
            )
        )
        await controller.prepareTask?.value

        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedCredentials.map(\.password) == ["QuickPassword"])
        #expect(harness.engine.exportUserKeyForKeystoreCallCount == 0)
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
        #expect(capabilities["ProvidesPasskeys"] as? Bool == true)
        #expect(capabilities["ProvidesOneTimeCodes"] as? Bool == true)
        #expect(capabilities["ShowsConfigurationUI"] == nil)
        #expect(attributes["ASCredentialProviderExtensionShowsConfigurationUI"] as? Bool == false)
    }

    @Test
    @MainActor
    func providePasskeyWithoutUserInteractionAndInteractiveAssertionWorkOniOS() async throws {
        let harness = try iOSAutoFillTestHarness.make(
            prepopulateSignedInLocked: true,
            credentialStoreEnabled: true
        )
        defer { harness.cleanup() }

        let seedClientData = Data(#"{"type":"webauthn.create","challenge":"Y2hhbGxlbmdl","origin":"https://github.com","crossOrigin":false}"#.utf8)
        let createdPasskey = try RealCoffeeCore.createPasskeyCredential(
            FfiCreatePasskeyRequest(
                rpId: "github.com",
                rpName: "GitHub",
                userHandle: Data("user-octocat".utf8),
                userName: "octocat",
                userDisplayName: "Octocat",
                clientData: .json(clientDataJson: seedClientData),
                pubKeyCredParams: [-7],
                discoverable: true,
                userVerified: true,
                creationDate: "2026-12-05T00:00:00Z",
                targetItemId: nil,
                itemName: "GitHub",
                excludeCredentialIds: []
            )
        )
        var ghItem = makeiOSAutoFillLogin(id: "gh-1", name: "GitHub", username: "octocat", uris: [("https://github.com", nil)])
        ghItem.login?.fido2Credentials = [createdPasskey.credential]
        harness.engine.storedItems = [ghItem]

        let assertClientDataJson = Data(#"{"type":"webauthn.get","challenge":"aW9zLWFzc2VydA","origin":"https://github.com","crossOrigin":false}"#.utf8)
        let assertClientDataHash = Data(SHA256.hash(data: assertClientDataJson))

        let ghIdentity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "github.com",
            userName: "octocat",
            credentialID: createdPasskey.credentialIdRaw,
            userHandle: Data("user-octocat".utf8),
            recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: "gh-1",
                credentialIdRaw: createdPasskey.credentialIdRaw
            )
        )
        let ghRequest = ASPasskeyCredentialRequest(
            credentialIdentity: ghIdentity,
            clientDataHash: assertClientDataHash,
            userVerificationPreference: .preferred,
            supportedAlgorithms: [ASCOSEAlgorithmIdentifier]()
        )

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()

        controller.provideCredentialWithoutUserInteraction(for: ghRequest)
        await controller.assertionTask?.value
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)

        controller.prepareInterfaceToProvideCredential(for: ghRequest)
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedPasskeyAssertions.count == 1)

        let interactiveAssertion = try #require(responder.completedPasskeyAssertions.first)
        try RealCoffeeCore.verifyPasskeySignature(
            publicKeyCose: createdPasskey.publicKeyCose,
            authenticatorData: interactiveAssertion.authenticatorData,
            clientDataJson: assertClientDataJson,
            signature: interactiveAssertion.signature
        )

        let syncedPasskeys = harness.credentialStore.storedIdentities.compactMap { $0 as? ASPasskeyCredentialIdentity }
        #expect(syncedPasskeys.count == 1)
        #expect(syncedPasskeys.first?.credentialID == createdPasskey.credentialIdRaw)

        controller.provideCredentialWithoutUserInteraction(for: ghRequest)
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.count == 2)
    }

    @Test
    @MainActor
    func prepareInterfaceForPasskeyRegistrationAndExcludedCredentialsWorkOniOS() async throws {
        let harness = try iOSAutoFillTestHarness.make(
            prepopulateSignedInLocked: true,
            credentialStoreEnabled: true
        )
        defer { harness.cleanup() }

        let createClientDataJson = Data(#"{"type":"webauthn.create","challenge":"aW9zLXJlZw","origin":"https://example.org","crossOrigin":false}"#.utf8)
        let createClientDataHash = Data(SHA256.hash(data: createClientDataJson))
        let regIdentity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "example.org",
            userName: "alice@example.org",
            credentialID: Data(),
            userHandle: Data("user-ios-1".utf8),
            recordIdentifier: nil
        )
        let regRequest = ASPasskeyCredentialRequest(
            credentialIdentity: regIdentity,
            clientDataHash: createClientDataHash,
            userVerificationPreference: .required,
            supportedAlgorithms: [.ES256]
        )

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()

        controller.prepareInterface(forPasskeyRegistration: regRequest)
        await controller.prepareTask?.value

        #expect(harness.store.status == .unlocked)
        #expect(viewModel.isPasskeyRegistrationMode)
        viewModel.passkeyItemName = "Example iOS Passkey"
        await viewModel.registerPasskeyAsNewLogin(responder: responder)

        #expect(responder.completedPasskeyRegistrations.count == 1)
        let registered = try #require(responder.completedPasskeyRegistrations.first)
        #expect(registered.relyingParty == "example.org")
        #expect(registered.clientDataHash == createClientDataHash)
        #expect(!registered.credentialID.isEmpty)
        #expect(!registered.attestationObject.isEmpty)

        let syncedPasskeys = harness.credentialStore.storedIdentities.compactMap { $0 as? ASPasskeyCredentialIdentity }
        #expect(syncedPasskeys.count == 1)
        #expect(syncedPasskeys.first?.credentialID == registered.credentialID)

        let listParams = AutoFillPasskeyRequestParameters(
            relyingPartyIdentifier: "example.org",
            clientDataHash: createClientDataHash,
            userVerificationPreference: .preferred,
            allowedCredentials: [registered.credentialID]
        )
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "example.org", type: .domain)],
            passkeyParameters: listParams,
            responder: responder
        )
        #expect(viewModel.matchingPasskeys.count == 1)
        let selectedPasskey = try #require(viewModel.matchingPasskeys.first)
        await viewModel.selectPasskey(selectedPasskey, responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(responder.completedPasskeyAssertions.first?.credentialID == registered.credentialID)

        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "example.org", type: .domain)],
            passkeyRegistrationRequest: regRequest,
            excludedCredentialIds: [registered.credentialID],
            responder: responder
        )
        await viewModel.registerPasskeyAsNewLogin(responder: responder)
        #expect(responder.completedPasskeyRegistrations.count == 1)
        #expect(!responder.cancelledErrors.isEmpty)
        if #available(iOS 18.0, *) {
            #expect(responder.cancelledErrors.last?.code == ASExtensionError.matchedExcludedCredential.rawValue)
        }
    }

    @Test
    @MainActor
    func selectingARepromptLoginNeedsAMasterPasswordVerificationInEveryRequestOniOS() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let bank = makeiOSAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [bank]

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        let request = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain),
                user: "alice",
                recordIdentifier: "bank-1"
            )
        )

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string == nil)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        await viewModel.select(bank, responder: responder)?.value
        #expect(responder.completedCredentials.isEmpty)

        viewModel.masterPassword = "WrongPassword"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.errorMessage == "Invalid master password")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.map(\.password) == ["BankPassword"])
        #expect(viewModel.masterPasswordPrompt == nil)

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value
        #expect(responder.completedCredentials.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(harness.engine.verifyMasterPasswordCallCount == 2)
    }

    @Test
    @MainActor
    func passkeyUserVerificationFlagReflectsWhatHappenedOniOS() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let seedClientData = Data(#"{"type":"webauthn.create","challenge":"aW9zLXV2","origin":"https://github.com","crossOrigin":false}"#.utf8)
        let created = try RealCoffeeCore.createPasskeyCredential(
            FfiCreatePasskeyRequest(
                rpId: "github.com",
                rpName: "GitHub",
                userHandle: Data("user-octocat".utf8),
                userName: "octocat",
                userDisplayName: nil,
                clientData: .json(clientDataJson: seedClientData),
                pubKeyCredParams: [-7],
                discoverable: true,
                userVerified: false,
                creationDate: "2026-12-05T00:00:00Z",
                targetItemId: nil,
                itemName: "GitHub",
                excludeCredentialIds: []
            )
        )
        var ghItem = makeiOSAutoFillLogin(id: "gh-1", name: "GitHub", username: "octocat", uris: [("https://github.com", nil)])
        ghItem.login?.fido2Credentials = [created.credential]
        harness.engine.storedItems = [ghItem]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let clientDataJson = Data(#"{"type":"webauthn.get","challenge":"aW9zLXV2LWdldA","origin":"https://github.com","crossOrigin":false}"#.utf8)
        func request(
            _ preference: ASAuthorizationPublicKeyCredentialUserVerificationPreference
        ) -> ASPasskeyCredentialRequest {
            ASPasskeyCredentialRequest(
                credentialIdentity: ASPasskeyCredentialIdentity(
                    relyingPartyIdentifier: "github.com",
                    userName: "octocat",
                    credentialID: created.credentialIdRaw,
                    userHandle: Data("user-octocat".utf8),
                    recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                        itemId: "gh-1",
                        credentialIdRaw: created.credentialIdRaw
                    )
                ),
                clientDataHash: Data(SHA256.hash(data: clientDataJson)),
                userVerificationPreference: preference,
                supportedAlgorithms: [ASCOSEAlgorithmIdentifier]()
            )
        }
        func userVerified(_ assertion: ASPasskeyAssertionCredential?) throws -> Bool {
            let data = try #require(assertion?.authenticatorData)
            try RealCoffeeCore.verifyPasskeySignature(
                publicKeyCose: created.publicKeyCose,
                authenticatorData: data,
                clientDataJson: clientDataJson,
                signature: try #require(assertion?.signature)
            )
            return data.count > 32 && data[data.startIndex + 32] & 0x04 != 0
        }

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.provideCredentialWithoutUserInteraction(for: request(.required))
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)

        controller.provideCredentialWithoutUserInteraction(for: request(.preferred))
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(try !userVerified(responder.completedPasskeyAssertions.last))
        #expect(harness.engine.lastAssertPasskeyRequest?.userVerified == false)

        controller.prepareInterfaceToProvideCredential(for: request(.required))
        await controller.prepareTask?.value
        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(responder.completedPasskeyAssertions.count == 2)
        #expect(try userVerified(responder.completedPasskeyAssertions.last))

        controller.prepareInterfaceToProvideCredential(for: request(.discouraged))
        await controller.prepareTask?.value
        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(responder.completedPasskeyAssertions.count == 3)
        #expect(try !userVerified(responder.completedPasskeyAssertions.last))
    }

    @Test(.serialized, arguments: [
        (iOSAutoFillPreparationSuspension.beforeStart, iOSAutoFillPreparationInterruption.teardown),
        (.bootstrap, .teardown),
        (.bootstrap, .userCancel),
        (.bootstrap, .none),
        (.biometricUnlock, .teardown),
        (.biometricUnlock, .userCancel),
        (.biometricUnlock, .none),
    ])
    @MainActor
    func interruptedPasswordPreparationNeverCompletesTheRequestOniOS(
        suspension: iOSAutoFillPreparationSuspension,
        interruption: iOSAutoFillPreparationInterruption
    ) async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeiOSAutoFillLogin(
                id: "quick-1",
                name: "Quick Site",
                username: "quickuser",
                password: "QuickPassword",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [("https://quick.example", nil)]
            ),
        ]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        switch suspension {
        case .beforeStart:
            break
        case .bootstrap:
            harness.engine.profileGate = gate
        case .biometricUnlock:
            harness.engine.unlockGate = gate
        }

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()
        controller.prepareInterfaceToProvideCredential(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "quick.example", type: .domain),
                    user: "quickuser",
                    recordIdentifier: "quick-1"
                )
            )
        )
        let task = try #require(controller.prepareTask)
        if suspension != .beforeStart {
            try await gate.waitUntilEntered()
        }
        switch interruption {
        case .teardown:
            controller.viewDidDisappear(false)
        case .userCancel:
            viewModel.cancel(responder: responder)
        case .none:
            break
        }
        gate.open()
        await task.value

        switch interruption {
        case .none:
            #expect(responder.completedCredentials.map(\.user) == ["quickuser"])
            #expect(responder.cancelledErrors.isEmpty)
            #expect(harness.store.frecency["quick-1"]?.useCount == 1)
            #expect(harness.pasteboard.string != nil)
            #expect(harness.biometrics.callCount == 1)
        case .teardown, .userCancel:
            #expect(responder.completedCredentials.isEmpty)
            #expect(harness.store.frecency["quick-1"] == nil)
            #expect(harness.pasteboard.string == nil)
            #expect(harness.biometrics.callCount == (suspension == .biometricUnlock ? 1 : 0))
            #expect(viewModel.errorMessage == nil)
            if interruption == .userCancel {
                #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
                #expect(!viewModel.isLoading)
            } else {
                #expect(responder.cancelledErrors.isEmpty)
            }
        }
    }

    @Test(.serialized, arguments: [iOSAutoFillPreparationInterruption.teardown, .none])
    @MainActor
    func tearingDownTheExtensionWhilePasskeySigningIsSuspendedCompletesNoAssertionOniOS(
        interruption: iOSAutoFillPreparationInterruption
    ) async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeiOSAutoFillPasskeyAssertionFixture()
        harness.engine.storedItems = [fixture.item]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.assertPasskeyGate = gate

        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()
        controller.prepareInterfaceToProvideCredential(for: fixture.request)
        let task = try #require(controller.prepareTask)
        try await gate.waitUntilEntered()
        if interruption == .teardown {
            controller.viewDidDisappear(false)
        }
        gate.open()
        await task.value

        #expect(harness.engine.lastAssertPasskeyRequest?.itemId == "gh-1")
        #expect(responder.cancelledErrors.isEmpty)
        if interruption == .teardown {
            #expect(responder.completedPasskeyAssertions.isEmpty)
            #expect(harness.store.frecency["gh-1"] == nil)
        } else {
            #expect(responder.completedPasskeyAssertions.count == 1)
            #expect(harness.store.frecency["gh-1"]?.useCount == 1)
        }
    }
}

@Suite
struct iOSAutoFillRepromptBiometricTests {
    private static let repromptBiometricsReason = "Verify it is you to use this item"
    private static let bankServices = [ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain)]

    private static func repromptBank() -> FfiVaultItem {
        makeiOSAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
    }

    @MainActor
    private static func promptedFromPicker(
        _ harness: iOSAutoFillTestHarness
    ) async throws -> (viewModel: AutoFillViewModel, responder: MockiOSExtensionResponder) {
        let bank = repromptBank()
        harness.engine.storedItems = [bank]
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        await viewModel.prepare(serviceIdentifiers: bankServices, requestedRecordId: nil, responder: responder)
        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .unlocked)
        #expect(harness.store.canVerifyWithBiometrics)
        #expect(viewModel.matchedItems.map(\.id) == ["bank-1"])
        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)

        await viewModel.select(bank, responder: responder)?.value
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        return (viewModel, responder)
    }

    @Test
    @MainActor
    func theRepromptActionFollowsTheBiometryTypeAndTheStore() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let viewModel = AutoFillViewModel(store: harness.store)
        #expect(viewModel.repromptBiometricOffer(biometryType: .faceID) == nil)

        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        #expect(harness.store.canVerifyWithBiometrics)
        #expect(
            viewModel.repromptBiometricOffer(biometryType: .faceID)
                == AutoFillRepromptBiometricOffer(title: "Use Face ID", systemImage: "faceid")
        )
        #expect(
            viewModel.repromptBiometricOffer(biometryType: .touchID)
                == AutoFillRepromptBiometricOffer(title: "Use Touch ID", systemImage: "touchid")
        )
        #expect(viewModel.repromptBiometricOffer(biometryType: .none) == nil)

        harness.biometrics.available = false
        #expect(!harness.store.canVerifyWithBiometrics)
        #expect(viewModel.repromptBiometricOffer(biometryType: .faceID) == nil)
        #expect(viewModel.repromptBiometricOffer(biometryType: .touchID) == nil)
    }

    @Test
    @MainActor
    func faceIDOnTheRepromptPromptFillsThePickedLoginThroughTheBiometryOnlyLookup() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let (viewModel, responder) = try await Self.promptedFromPicker(harness)
        #expect(
            viewModel.repromptBiometricOffer(biometryType: .faceID)
                == AutoFillRepromptBiometricOffer(title: "Use Face ID", systemImage: "faceid")
        )

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(responder.completedCredentials.map(\.user) == ["alice"])
        #expect(responder.completedCredentials.map(\.password) == ["BankPassword"])
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
        #expect(harness.biometrics.authenticateCallCount == 0)
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(viewModel.errorMessage == nil)
        #expect(!viewModel.isLoading)
    }

    @Test(arguments: [BiometricAuthError.cancelled, BiometricAuthError.userFallback])
    @MainActor
    func anAbandonedFaceIDRepromptCompletesNothingAfterAFaceIDUnlock(_ error: BiometricAuthError) async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let (viewModel, responder) = try await Self.promptedFromPicker(harness)
        viewModel.masterPassword = "typed-so-far"
        harness.keychainBackend.authenticationGate = { throw error }

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(harness.pasteboard.string == nil)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(viewModel.errorMessage == nil)
        #expect(!viewModel.isLoading)
        #expect(viewModel.masterPassword == "typed-so-far")

        await viewModel.select(Self.repromptBank(), responder: responder)?.value
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
    }
}

@Suite
struct iOSAutoFillOneTimeCodeTests {
    private static let timestamp: UInt64 = 1_765_000_000
    private static let githubServices = [ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)]

    private static func github() -> FfiVaultItem {
        makeiOSAutoFillLogin(
            id: "gh-1",
            name: "GitHub",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://github.com", nil)]
        )
    }

    private static func plain() -> FfiVaultItem {
        makeiOSAutoFillLogin(
            id: "plain-1",
            name: "Plain",
            password: "PlainPassword",
            uris: [("https://github.com", nil)]
        )
    }

    private static func bank() -> FfiVaultItem {
        makeiOSAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
    }

    @available(iOS 18.0, *)
    private static func request(
        recordIdentifier: String?,
        host: String = "bank.example"
    ) -> ASOneTimeCodeCredentialRequest {
        ASOneTimeCodeCredentialRequest(
            credentialIdentity: ASOneTimeCodeCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: host, type: .domain),
                label: "alice",
                recordIdentifier: recordIdentifier
            )
        )
    }

    @MainActor
    private static func fixedClockViewModel(_ harness: iOSAutoFillTestHarness) -> AutoFillViewModel {
        AutoFillViewModel(
            store: harness.store,
            clock: VaultStoreClock(
                now: { Date(timeIntervalSince1970: TimeInterval(timestamp)) },
                sleep: VaultStoreClock.live.sleep
            )
        )
    }

    @MainActor
    private static func expectedCode(_ harness: iOSAutoFillTestHarness, _ item: FfiVaultItem) throws -> String {
        try #require(try harness.store.totpCode(for: item, timestampSecs: timestamp)).code
    }

    @Test
    @MainActor
    @available(iOS 18.0, *)
    func withoutInteractionOnlyAnUnlockedNonRepromptLoginGetsItsCurrentCode() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.bank()]
        let responder = MockiOSExtensionResponder()
        let viewModel = Self.fixedClockViewModel(harness)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        try await harness.store.bootstrap()
        #expect(harness.store.status == .locked)
        controller.provideCredentialWithoutUserInteraction(
            for: Self.request(recordIdentifier: "gh-1", host: "github.com")
        )
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userInteractionRequired.rawValue])

        try await harness.store.unlockWithBiometrics()
        controller.provideCredentialWithoutUserInteraction(for: Self.request(recordIdentifier: "bank-1"))
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)
        #expect(viewModel.masterPasswordPrompt == nil)

        controller.provideCredentialWithoutUserInteraction(
            for: Self.request(recordIdentifier: "gh-1", host: "github.com")
        )
        #expect(responder.completedOneTimeCodes == [try Self.expectedCode(harness, Self.github())])
        #expect(responder.cancelledErrors.count == 2)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string == nil)
        #expect(harness.store.frecency["gh-1"]?.useCount == 1)
    }

    @Test
    @MainActor
    @available(iOS 18.0, *)
    func aRepromptCodeRequestAfterAFaceIDUnlockNeedsTheMasterPasswordInEveryRequest() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.bank()]
        let responder = MockiOSExtensionResponder()
        let viewModel = Self.fixedClockViewModel(harness)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: Self.request(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.isOneTimeCodeMode)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        viewModel.masterPassword = "WrongPassword"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.errorMessage == "Invalid master password")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedOneTimeCodes == [try Self.expectedCode(harness, Self.bank())])
        #expect(viewModel.masterPasswordPrompt == nil)

        controller.prepareInterfaceToProvideCredential(for: Self.request(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(responder.completedOneTimeCodes.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(harness.engine.verifyMasterPasswordCallCount == 2)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(harness.pasteboard.string == nil)
    }

    @Test
    @MainActor
    @available(iOS 18.0, *)
    func theCodeListOffersOnlyLoginsWithATotpSecretAndARepromptOneWaitsForTheMasterPassword() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.plain(), Self.bank()]
        let responder = MockiOSExtensionResponder()
        let viewModel = Self.fixedClockViewModel(harness)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareOneTimeCodeCredentialList(for: Self.githubServices)
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(viewModel.isOneTimeCodeMode)
        #expect(Set(viewModel.activeLoginItems.map(\.id)) == ["gh-1", "bank-1"])
        #expect(viewModel.matchedItems.map(\.id) == ["gh-1"])
        #expect(viewModel.otherItems.map(\.id) == ["bank-1"])
        viewModel.searchQuery = "Plain"
        #expect(viewModel.searchResultItems.isEmpty)
        viewModel.searchQuery = ""

        await viewModel.select(Self.bank(), responder: responder)?.value
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        viewModel.masterPassword = "WrongPassword"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedOneTimeCodes.isEmpty)

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedOneTimeCodes == [try Self.expectedCode(harness, Self.bank())])

        controller.prepareOneTimeCodeCredentialList(for: Self.githubServices)
        await controller.prepareTask?.value
        await viewModel.select(Self.github(), responder: responder)?.value
        #expect(responder.completedOneTimeCodes == [
            try Self.expectedCode(harness, Self.bank()),
            try Self.expectedCode(harness, Self.github()),
        ])
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(harness.pasteboard.string == nil)
    }

    @Test
    @MainActor
    @available(iOS 18.0, *)
    func faceIDOnTheRepromptPromptReleasesTheCodeAndAnAbandonedOneReleasesNothing() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.bank()]
        let responder = MockiOSExtensionResponder()
        let viewModel = Self.fixedClockViewModel(harness)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareOneTimeCodeCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain)]
        )
        await controller.prepareTask?.value
        #expect(harness.store.canVerifyWithBiometrics)
        await viewModel.select(Self.bank(), responder: responder)?.value
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        harness.keychainBackend.authenticationGate = { throw BiometricAuthError.cancelled }
        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        harness.biometrics.attach(to: harness.keychainBackend)
        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(responder.completedOneTimeCodes == [try Self.expectedCode(harness, Self.bank())])
        #expect(harness.keychainBackend.biometryOnlyReadReasons.count == 2)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
    }

    @Test
    @MainActor
    @available(iOS 18.0, *)
    func aLockWhileACodeRequestIsPendingReleasesNoCode() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.bank()]
        let responder = MockiOSExtensionResponder()
        let viewModel = Self.fixedClockViewModel(harness)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: Self.request(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.verifyGate = gate
        viewModel.masterPassword = "MasterPassword!2026"
        let verifying = Task { await viewModel.verifyMasterPassword(responder: responder) }
        try await gate.waitUntilEntered()
        try await harness.store.lock()
        gate.open()
        await verifying.value
        harness.engine.verifyGate = nil
        #expect(harness.store.status == .locked)
        #expect(responder.completedOneTimeCodes.isEmpty)

        await viewModel.unlockWithBiometrics(responder: responder)
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        controller.prepareOneTimeCodeCredentialList(for: Self.githubServices)
        await controller.prepareTask?.value
        #expect(viewModel.matchedItems.map(\.id) == ["gh-1"])
        try await harness.store.lock()
        await viewModel.select(Self.github(), responder: responder)?.value
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string == nil)
    }

    @Test
    @MainActor
    @available(iOS 18.0, *)
    func aRecordIdentifierForNoItemWithATotpSecretIsNotFound() async throws {
        let harness = try iOSAutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.plain()]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        let responder = MockiOSExtensionResponder()
        let viewModel = Self.fixedClockViewModel(harness)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        let recordIdentifiers: [String?] = ["missing", "plain-1", nil]
        for recordIdentifier in recordIdentifiers {
            let request = Self.request(recordIdentifier: recordIdentifier, host: "github.com")
            controller.provideCredentialWithoutUserInteraction(for: request)
            controller.prepareInterfaceToProvideCredential(for: request)
            await controller.prepareTask?.value
        }

        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == Array(
            repeating: ASExtensionError.credentialIdentityNotFound.rawValue,
            count: 6
        ))
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(harness.pasteboard.string == nil)
    }
}

final class iOSAutoFillManualSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var nextId = 0
    private var sleepers: [Int: CheckedContinuation<Void, any Error>] = [:]
    private var requested: [Duration] = []
    private var elapsed = 0

    var clock: VaultStoreClock {
        VaultStoreClock(now: { Date() }, sleep: { [self] duration in try await sleep(duration) })
    }

    var requestedDurations: [Duration] {
        lock.withLock { requested }
    }

    var elapsedCount: Int {
        lock.withLock { elapsed }
    }

    func sleep(_ duration: Duration) async throws {
        let id = lock.withLock {
            nextId += 1
            requested.append(duration)
            return nextId
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelled = lock.withLock {
                    guard !Task.isCancelled else {
                        return true
                    }
                    sleepers[id] = continuation
                    return false
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let continuation = lock.withLock { sleepers.removeValue(forKey: id) }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func elapse() {
        let due = lock.withLock {
            let due = Array(sleepers.values)
            sleepers = [:]
            elapsed += due.count
            return due
        }
        due.forEach { $0.resume() }
    }

    func waitUntilSleeping() async throws {
        for _ in 0..<2000 {
            if lock.withLock({ !sleepers.isEmpty }) {
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw POSIXError(.ETIMEDOUT)
    }
}

@Suite
struct iOSAutoFillRefreshBeforeFillTests {
    private static let services = [ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)]

    private static func github(password: String = "LocalPassword", reprompt: UInt8? = nil) -> FfiVaultItem {
        makeiOSAutoFillLogin(
            id: "gh-1",
            name: "GitHub",
            username: "octocat",
            password: password,
            uris: [("https://github.com", nil)],
            reprompt: reprompt
        )
    }

    private static func passwordRequest() -> ASPasswordCredentialRequest {
        ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: services[0],
                user: "octocat",
                recordIdentifier: "gh-1"
            )
        )
    }

    @MainActor
    private static func waitUntilRefreshEnds(_ harness: iOSAutoFillTestHarness) async throws {
        for _ in 0..<2000 {
            if harness.engine.refreshCallCount > 0 && !harness.store.syncInProgress {
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw POSIXError(.ETIMEDOUT)
    }

    @MainActor
    private static func requestFill(
        _ viewModel: AutoFillViewModel,
        responder: MockiOSExtensionResponder
    ) -> Task<Void, Never> {
        Task { @MainActor in
            await viewModel.prepare(serviceIdentifiers: services, requestedRecordId: "gh-1", responder: responder)
        }
    }

    @Test
    @MainActor
    func anUnchangedVaultFillsAtTheEndOfTheUnlockWithoutWaiting() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        await viewModel.prepare(serviceIdentifiers: Self.services, requestedRecordId: "gh-1", responder: responder)

        #expect(harness.engine.refreshCallCount == 1)
        #expect(responder.completedCredentials.map(\.password) == ["LocalPassword"])
        #expect(sleep.elapsedCount == 0)
        #expect(!viewModel.isLoading)
    }

    @Test
    @MainActor
    func aChangeThatLandsInsideTheCapFillsTheNewPassword() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: responder)
        try await sleep.waitUntilSleeping()
        #expect(harness.store.status == .unlocked)
        #expect(viewModel.isLoading)
        #expect(responder.completedCredentials.isEmpty)
        gate.open()
        await fill.value

        #expect(responder.completedCredentials.map(\.password) == ["ServerPassword"])
        #expect(sleep.elapsedCount == 0)
        #expect(!viewModel.isLoading)
    }

    @Test
    @MainActor
    func aRefreshThatOutlastsTheCapFillsTheLocalPasswordAtTheCap() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: responder)
        try await sleep.waitUntilSleeping()
        #expect(sleep.requestedDurations == [AutoFillViewModel.refreshWaitCap])
        #expect(responder.completedCredentials.isEmpty)
        sleep.elapse()
        await fill.value

        #expect(responder.completedCredentials.map(\.password) == ["LocalPassword"])
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)
        #expect(responder.completedCredentials.count == 1)
        #expect(responder.cancelledErrors.isEmpty)
    }

    @Test
    @MainActor
    func aFailedRefreshEndsTheWaitAtOnce() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshFailure = .Network(message: "offline")
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: responder)
        try await sleep.waitUntilSleeping()
        gate.open()
        await fill.value

        #expect(responder.completedCredentials.map(\.password) == ["LocalPassword"])
        #expect(sleep.elapsedCount == 0)
    }

    @Test
    @MainActor
    func aPickWhileTheRefreshIsInFlightFillsTheNewPasswordWhenItLandsInsideTheCap() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        await viewModel.prepare(serviceIdentifiers: Self.services, responder: responder)
        #expect(harness.store.status == .unlocked)
        #expect(viewModel.matchedItems.map(\.login?.password) == ["LocalPassword"])
        #expect(sleep.requestedDurations.isEmpty)

        let pick = viewModel.select(Self.github(), responder: responder)
        #expect(viewModel.isLoading)
        try await sleep.waitUntilSleeping()
        #expect(responder.completedCredentials.isEmpty)
        gate.open()
        await pick?.value

        #expect(responder.completedCredentials.map(\.password) == ["ServerPassword"])
        #expect(viewModel.matchedItems.map(\.login?.password) == ["ServerPassword"])
        #expect(sleep.elapsedCount == 0)
    }

    @Test
    @MainActor
    func theNoInteractionPathAnswersAtOnceAndLeavesARefreshForTheNextRequest() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        viewModel.provideCredentialWithoutUserInteraction(for: Self.passwordRequest(), responder: responder)

        #expect(responder.completedCredentials.map(\.password) == ["LocalPassword"])
        try await gate.waitUntilEntered()
        #expect(sleep.requestedDurations.isEmpty)
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)

        viewModel.provideCredentialWithoutUserInteraction(for: Self.passwordRequest(), responder: responder)
        #expect(responder.completedCredentials.map(\.password) == ["LocalPassword", "ServerPassword"])
    }

    @Test
    @MainActor
    func aHangingRefreshDelaysAPickByTheCapAndNoMore() async throws {
        #expect(AutoFillViewModel.refreshWaitCap == .milliseconds(1500))
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)
        await viewModel.prepare(serviceIdentifiers: Self.services, responder: responder)
        try await gate.waitUntilEntered()
        #expect(sleep.requestedDurations.isEmpty)

        let pick = viewModel.select(Self.github(), responder: responder)
        try await sleep.waitUntilSleeping()
        #expect(sleep.requestedDurations == [AutoFillViewModel.refreshWaitCap])
        #expect(responder.completedCredentials.isEmpty)
        sleep.elapse()
        await pick?.value

        #expect(responder.completedCredentials.map(\.password) == ["LocalPassword"])
        #expect(!viewModel.isLoading)
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)
        #expect(responder.completedCredentials.count == 1)
    }

    @Test
    @MainActor
    func aRepromptFlagTurnedOnByTheRefreshAsksForTheMasterPassword() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword", reprompt: 1)]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: responder)
        try await sleep.waitUntilSleeping()
        gate.open()
        await fill.value

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "GitHub")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.map(\.password) == ["ServerPassword"])
    }

    @Test
    @MainActor
    func aRefreshThatLandsAfterASecondRequestBeganAnswersNeither() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let first = MockiOSExtensionResponder()
        let second = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: first)
        try await sleep.waitUntilSleeping()
        await viewModel.prepare(serviceIdentifiers: Self.services, responder: second)
        #expect(!viewModel.isLoading)
        gate.open()
        await fill.value
        try await Self.waitUntilRefreshEnds(harness)

        #expect(first.completedCredentials.isEmpty)
        #expect(first.cancelledErrors.isEmpty)
        #expect(second.completedCredentials.isEmpty)
        #expect(second.cancelledErrors.isEmpty)
        #expect(harness.engine.refreshCallCount == 1)
        #expect(viewModel.matchedItems.map(\.login?.password) == ["ServerPassword"])
    }

    @Test
    @MainActor
    func aRefreshThatLandsAfterTheExtensionTearsDownCompletesNothing() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()

        controller.prepareInterfaceToProvideCredential(for: Self.passwordRequest())
        let fill = try #require(controller.prepareTask)
        try await sleep.waitUntilSleeping()
        controller.viewDidDisappear(false)
        await fill.value
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)
        await Task.yield()

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(sleep.elapsedCount == 0)
    }

    @Test
    @MainActor
    func aPickWhoseRefreshLandsAfterTheExtensionTearsDownCompletesNothing() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()
        controller.prepareCredentialList(for: Self.services)
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)

        let pick = viewModel.select(Self.github(), responder: responder)
        try await sleep.waitUntilSleeping()
        controller.viewDidDisappear(false)
        await pick?.value
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)
        await Task.yield()

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(sleep.elapsedCount == 0)
    }

    private static func work(password: String = "WorkPassword") -> FfiVaultItem {
        makeiOSAutoFillLogin(
            id: "gh-2",
            name: "GitHub Work",
            username: "hubot",
            password: password,
            uris: [("https://github.com", nil)]
        )
    }

    @Test
    @MainActor
    func aPickDuringTheAutomaticWaitIsIgnoredAndTheRequestedRecordFills() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.work()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword"), Self.work(password: "WorkServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: responder)
        try await sleep.waitUntilSleeping()
        let pick = viewModel.select(Self.work(), responder: responder)
        gate.open()
        await fill.value
        await pick?.value
        try await Self.waitUntilRefreshEnds(harness)
        await Task.yield()

        #expect(responder.completedCredentials.map(\.password) == ["ServerPassword"])
        #expect(responder.cancelledErrors.isEmpty)
        #expect(!viewModel.isLoading)
    }

    @Test
    @MainActor
    func aSecondPickDuringAPickWaitSupersedesTheFirst() async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.work()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword"), Self.work(password: "WorkServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)
        await viewModel.prepare(serviceIdentifiers: Self.services, responder: responder)

        let first = viewModel.select(Self.github(), responder: responder)
        try await sleep.waitUntilSleeping()
        let second = viewModel.select(Self.work(), responder: responder)
        await first?.value
        #expect(viewModel.isLoading)
        #expect(responder.completedCredentials.isEmpty)
        gate.open()
        await second?.value
        try await Self.waitUntilRefreshEnds(harness)
        await Task.yield()

        #expect(responder.completedCredentials.map(\.password) == ["WorkServerPassword"])
        #expect(responder.cancelledErrors.isEmpty)
        #expect(!viewModel.isLoading)
    }

    @Test(.serialized, arguments: iOSAutoFillRefreshWaitKind.allCases, iOSAutoFillRefreshWaitEnding.allCases)
    @MainActor
    func cancelDuringAWaitLeavesNothingThatCompletesLater(
        wait: iOSAutoFillRefreshWaitKind,
        ending: iOSAutoFillRefreshWaitEnding
    ) async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)
        let pending: Task<Void, Never>?
        switch wait {
        case .automatic:
            pending = Self.requestFill(viewModel, responder: responder)
        case .pick:
            await viewModel.prepare(serviceIdentifiers: Self.services, responder: responder)
            pending = viewModel.select(Self.github(), responder: responder)
        }
        try await sleep.waitUntilSleeping()

        viewModel.cancel(responder: responder)
        switch ending {
        case .refreshLands:
            gate.open()
        case .capExpires:
            sleep.elapse()
        }
        await pending?.value
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)
        await Task.yield()

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
        #expect(!viewModel.isLoading)
    }

    @Test(.serialized, arguments: iOSAutoFillRefreshWaitKind.allCases)
    @MainActor
    func tearingDownTheExtensionDuringAWaitLeavesNothingLoading(wait: iOSAutoFillRefreshWaitKind) async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = iOSAutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = iOSAutoFillManualSleep()
        let responder = MockiOSExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.loadViewIfNeeded()
        let pending: Task<Void, Never>?
        switch wait {
        case .automatic:
            controller.prepareInterfaceToProvideCredential(for: Self.passwordRequest())
            pending = controller.prepareTask
        case .pick:
            controller.prepareCredentialList(for: Self.services)
            await controller.prepareTask?.value
            pending = viewModel.select(Self.github(), responder: responder)
        }
        try await sleep.waitUntilSleeping()
        #expect(viewModel.isLoading)

        controller.viewDidDisappear(false)
        await pending?.value

        #expect(!viewModel.isLoading)
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)
        await Task.yield()
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
    }

    @MainActor
    private static func unlockedViewModelWithGatedVerification(
        _ harness: iOSAutoFillTestHarness,
        items: [FfiVaultItem],
        refreshRunning: Bool
    ) async throws -> (viewModel: AutoFillViewModel, sleep: iOSAutoFillManualSleep, refreshGate: iOSAutoFillCallGate, verificationGate: iOSAutoFillCallGate) {
        harness.engine.storedItems = items
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        let refreshGate = iOSAutoFillCallGate()
        if refreshRunning {
            harness.engine.refreshGate = refreshGate
        }
        let verificationGate = iOSAutoFillCallGate()
        harness.biometrics.authenticateGate = verificationGate
        let sleep = iOSAutoFillManualSleep()
        return (AutoFillViewModel(store: harness.store, clock: sleep.clock), sleep, refreshGate, verificationGate)
    }

    @MainActor
    private static func settleRefresh(
        _ harness: iOSAutoFillTestHarness,
        refreshGate: iOSAutoFillCallGate,
        refreshRunning: Bool
    ) async throws {
        guard !refreshRunning else {
            try await refreshGate.waitUntilEntered()
            return
        }
        try await waitUntilRefreshEnds(harness)
        await Task.yield()
    }

    @MainActor
    private static func pickWhileAPasskeyOperationWaitsForVerification(
        _ item: FfiVaultItem,
        viewModel: AutoFillViewModel,
        responder: MockiOSExtensionResponder,
        harness: iOSAutoFillTestHarness,
        refreshGate: iOSAutoFillCallGate,
        sleep: iOSAutoFillManualSleep
    ) async throws {
        #expect(viewModel.isLoading)
        let pick = viewModel.select(item, responder: responder)
        #expect(viewModel.isLoading)
        refreshGate.open()
        try await waitUntilRefreshEnds(harness)
        await pick?.value
        await Task.yield()

        #expect(viewModel.isLoading)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(responder.completedPasskeyRegistrations.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(sleep.requestedDurations.isEmpty)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aPickWhileAPasskeyAssertionWaitsForVerificationIsIgnored(refreshRunning: Bool) async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        let fixture = try makeiOSAutoFillPasskeyAssertionFixture()
        let setup = try await Self.unlockedViewModelWithGatedVerification(
            harness,
            items: [fixture.item],
            refreshRunning: refreshRunning
        )
        defer { setup.refreshGate.open() }
        defer { setup.verificationGate.open() }
        let responder = MockiOSExtensionResponder()
        let viewModel = setup.viewModel
        await viewModel.prepare(
            serviceIdentifiers: Self.services,
            passkeyParameters: AutoFillPasskeyRequestParameters(
                relyingPartyIdentifier: "github.com",
                clientDataHash: fixture.request.clientDataHash,
                userVerificationPreference: .required,
                allowedCredentials: []
            ),
            responder: responder
        )
        try await Self.settleRefresh(harness, refreshGate: setup.refreshGate, refreshRunning: refreshRunning)
        let entry = try #require(viewModel.matchingPasskeys.first)
        let assertion = Task { @MainActor in
            await viewModel.selectPasskey(entry, responder: responder)
        }
        try await setup.verificationGate.waitUntilEntered()

        try await Self.pickWhileAPasskeyOperationWaitsForVerification(
            fixture.item,
            viewModel: viewModel,
            responder: responder,
            harness: harness,
            refreshGate: setup.refreshGate,
            sleep: setup.sleep
        )
        setup.verificationGate.open()
        await assertion.value

        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.completedPasskeyRegistrations.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(!viewModel.isLoading)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aPickWhileAPasskeyRegistrationWaitsForVerificationIsIgnored(refreshRunning: Bool) async throws {
        let harness = try iOSAutoFillTestHarness.make()
        defer { harness.cleanup() }
        let setup = try await Self.unlockedViewModelWithGatedVerification(
            harness,
            items: [Self.github()],
            refreshRunning: refreshRunning
        )
        defer { setup.refreshGate.open() }
        defer { setup.verificationGate.open() }
        let responder = MockiOSExtensionResponder()
        let viewModel = setup.viewModel
        let createClientDataJson = Data(#"{"type":"webauthn.create","challenge":"aW9zLXBpY2s","origin":"https://example.org","crossOrigin":false}"#.utf8)
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "example.org", type: .domain)],
            passkeyRegistrationRequest: ASPasskeyCredentialRequest(
                credentialIdentity: ASPasskeyCredentialIdentity(
                    relyingPartyIdentifier: "example.org",
                    userName: "alice@example.org",
                    credentialID: Data(),
                    userHandle: Data("user-ios-pick".utf8),
                    recordIdentifier: nil
                ),
                clientDataHash: Data(SHA256.hash(data: createClientDataJson)),
                userVerificationPreference: .required,
                supportedAlgorithms: [.ES256]
            ),
            responder: responder
        )
        try await Self.settleRefresh(harness, refreshGate: setup.refreshGate, refreshRunning: refreshRunning)
        let registration = Task { @MainActor in
            await viewModel.registerPasskeyAsNewLogin(responder: responder)
        }
        try await setup.verificationGate.waitUntilEntered()

        try await Self.pickWhileAPasskeyOperationWaitsForVerification(
            Self.github(),
            viewModel: viewModel,
            responder: responder,
            harness: harness,
            refreshGate: setup.refreshGate,
            sleep: setup.sleep
        )
        setup.verificationGate.open()
        await registration.value

        #expect(responder.completedPasskeyRegistrations.count == 1)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(!viewModel.isLoading)
    }
}

enum iOSAutoFillRefreshWaitKind: CaseIterable, Sendable {
    case automatic
    case pick
}

enum iOSAutoFillRefreshWaitEnding: CaseIterable, Sendable {
    case refreshLands
    case capExpires
}
