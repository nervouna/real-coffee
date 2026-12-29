import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security
import RealCoffeeKit
import Testing

@MainActor
final class MockExtensionResponder: CredentialProviderExtensionResponding {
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

    @available(macOS 15.0, *)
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

    var authenticationGate: (@Sendable () throws -> Void)?

    func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        try authenticationGate?()
        return try load(query)
    }

    private var biometryOnlyReads: [String] = []

    var biometryOnlyReadReasons: [String] {
        lock.withLock { biometryOnlyReads }
    }

    func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        lock.withLock { biometryOnlyReads.append(reason) }
        try authenticationGate?()
        return try load(query)
    }
}

final class AutoFillCallGate: @unchecked Sendable {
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

    func waitUntilEntered(times: Int = 1) async throws {
        for _ in 0..<2000 {
            if condition.withLock({ entered }) >= times {
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw POSIXError(.ETIMEDOUT)
    }
}

final class AutoFillMockBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    var authenticateGate: AutoFillCallGate?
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
        let (result, gate) = lock.withLock {
            authenticateCallCount += 1
            return (nextResult, authenticateGate)
        }
        await gate?.passAsync()
        try result.get()
    }

    func gateKeychainRead() throws {
        let (result, delay) = lock.withLock {
            callCount += 1
            return (nextResult, UInt64(0))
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

    func attach(to backend: AutoFillMockKeychainBackend) {
        backend.authenticationGate = { [self] in try gateKeychainRead() }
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
    var nextItemNumber = 1
    var publicKeyCoseByCredentialId: [Data: Data] = [:]
    var verifyGate: AutoFillCallGate?
    var profileGate: AutoFillCallGate?
    var createPasskeyGate: AutoFillCallGate?
    var deleteFailure: FfiError?
    var itemReadFailure: FfiError?
    private(set) var verifyMasterPasswordCallCount = 0
    private(set) var lastCreatePasskeyRequest: FfiCreatePasskeyRequest?
    private(set) var lastAssertPasskeyRequest: FfiAssertPasskeyRequest?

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
            return .unlocked
        }
    }

    var passwordUnlockGate: AutoFillCallGate?

    func unlockWithPassword(masterPassword: String) throws {
        let gate = withLock { passwordUnlockGate }
        gate?.pass()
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
    var userKeyUnlockGates: [AutoFillCallGate] = []

    func unlockWithUserKey(bytes: Data) throws {
        let gate = withLock { userKeyUnlockGates.isEmpty ? nil : userKeyUnlockGates.removeFirst() }
        gate?.pass()
        try withLock {
            unlockWithUserKeyCallCount += 1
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
        }
    }

    func sync() throws -> FfiSyncSummary {
        FfiSyncSummary(ciphers: 0, folders: 0, collections: 0, syncedAtMs: 0)
    }

    var refreshGate: AutoFillCallGate?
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
    func listAllItems() throws -> [FfiVaultItem] {
        try withLock {
            if let itemReadFailure {
                throw itemReadFailure
            }
            return storedItems
        }
    }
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
                revisionDate: "2026-12-05T00:00:00Z",
                creationDate: "2026-12-05T00:00:00Z",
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

    func softDeleteItem(id: String, expectedEpoch: UInt64?) throws { throw FfiError.VaultLocked }
    func restoreItem(id: String, expectedEpoch: UInt64?) throws -> FfiVaultItem { throw FfiError.VaultLocked }
    func deleteItem(id: String, expectedEpoch: UInt64?) throws {
        try withLock {
            if let deleteFailure {
                throw deleteFailure
            }
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            guard storedItems.contains(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing")
            }
            storedItems.removeAll { $0.id == id }
        }
    }
    func createFolder(name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder { throw FfiError.VaultLocked }
    func renameFolder(folder: FfiVaultFolder, name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder { throw FfiError.VaultLocked }
    func deleteFolder(folder: FfiVaultFolder, expectedEpoch: UInt64?) throws { throw FfiError.VaultLocked }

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

    func createPasskey(request: FfiCreatePasskeyRequest, expectedEpoch: UInt64?) throws -> FfiCreatePasskeyOutcome {
        let outcome = try commitPasskey(request: request)
        let gate = withLock { createPasskeyGate }
        gate?.pass()
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
        }
        return outcome
    }

    private func commitPasskey(request: FfiCreatePasskeyRequest) throws -> FfiCreatePasskeyOutcome {
        try withLock {
            guard currentStatus == .unlocked else { throw FfiError.VaultLocked }
            lastCreatePasskeyRequest = request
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
            publicKeyCoseByCredentialId[result.credentialIdRaw] = result.publicKeyCose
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
        try withLock {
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
}

actor RecordingCredentialIdentityStore: CredentialIdentityStoreClient {
    private(set) var replacedIdentityCounts: [Int] = []
    private(set) var replacedServices: [Set<String>] = []
    private(set) var replacedPasskeyCredentialIds: [Set<Data>] = []
    private(set) var removeAllCount = 0

    func state() async -> CredentialIdentityStoreState {
        CredentialIdentityStoreState(isEnabled: true, supportsIncrementalUpdates: false)
    }

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {
        replacedIdentityCounts.append(identities.count)
        replacedServices.append(Set(identities.map { "\($0.serviceIdentifier.type.rawValue):\($0.serviceIdentifier.identifier)" }))
        replacedPasskeyCredentialIds.append(Set(identities.compactMap { ($0 as? ASPasskeyCredentialIdentity)?.credentialID }))
    }

    func removeAllCredentialIdentities() async throws {
        removeAllCount += 1
    }
}

struct AutoFillTestHarness {
    let store: VaultStore
    let engine: AutoFillMockVaultEngine
    let environment: AppEnvironment
    let keychain: KeychainStore
    let keychainBackend: AutoFillMockKeychainBackend
    let identityStore: RecordingCredentialIdentityStore
    let biometrics: AutoFillMockBiometricAuthenticator
    let pasteboard: NSPasteboard
    let userDefaults: UserDefaults
    let defaultsSuiteName: String
    let tempDir: URL

    @MainActor
    static func make(
        prepopulateSignedInLocked: Bool = true,
        crossProcessNotifier: (any CrossProcessNotifying)? = nil
    ) throws -> AutoFillTestHarness {
        let suiteName = "io.damao.realcoffee.autofill.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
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
        let identityStore = RecordingCredentialIdentityStore()
        let store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 0),
            userDefaults: defaults,
            engine: engine,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: identityStore),
            crossProcessNotifier: crossProcessNotifier
        )
        return AutoFillTestHarness(
            store: store,
            engine: engine,
            environment: environment,
            keychain: keychain,
            keychainBackend: keychainBackend,
            identityStore: identityStore,
            biometrics: biometrics,
            pasteboard: pasteboard,
            userDefaults: defaults,
            defaultsSuiteName: suiteName,
            tempDir: tempDir
        )
    }

    @MainActor
    func makeStoreOnSameStorage(sharingDefaults: Bool = false) async throws -> VaultStore {
        let other = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: AutoFillMockBiometricAuthenticator(),
            clipboardService: ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 0),
            userDefaults: sharingDefaults ? userDefaults : nil,
            engine: engine,
            engineFactory: { [engine] _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: RecordingCredentialIdentityStore())
        )
        try await other.bootstrap()
        return other
    }

    func cleanup() {
        pasteboard.releaseGlobally()
        userDefaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }
}

func makeAutoFillLogin(
    id: String,
    name: String,
    username: String? = "octocat",
    password: String? = "Secret!123",
    totp: String? = nil,
    uris: [(String?, UInt8?)] = [],
    favorite: Bool = false,
    reprompt: UInt8? = nil,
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
        deletedDate: nil,
        isApiCredential: isApiCredential
    )
}

private func userVerifiedFlag(_ authenticatorData: Data) -> Bool {
    guard authenticatorData.count > 32 else {
        return false
    }
    return authenticatorData[authenticatorData.startIndex + 32] & 0x04 != 0
}

private struct AutoFillPasskeyFixture {
    let rpId: String
    let item: FfiVaultItem
    let created: FfiCreatePasskeyResult
    let clientDataJson: Data
    let clientDataHash: Data

    var serviceIdentifier: ASCredentialServiceIdentifier {
        ASCredentialServiceIdentifier(identifier: rpId, type: .domain)
    }

    var identity: ASPasskeyCredentialIdentity {
        ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: rpId,
            userName: item.login?.username ?? "",
            credentialID: created.credentialIdRaw,
            userHandle: Data("handle-\(item.id)".utf8),
            recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: item.id,
                credentialIdRaw: created.credentialIdRaw
            )
        )
    }

    func request(
        _ preference: ASAuthorizationPublicKeyCredentialUserVerificationPreference
    ) -> ASPasskeyCredentialRequest {
        ASPasskeyCredentialRequest(
            credentialIdentity: identity,
            clientDataHash: clientDataHash,
            userVerificationPreference: preference,
            supportedAlgorithms: [ASCOSEAlgorithmIdentifier]()
        )
    }

    func verifySignature(of assertion: ASPasskeyAssertionCredential) throws {
        try RealCoffeeCore.verifyPasskeySignature(
            publicKeyCose: created.publicKeyCose,
            authenticatorData: assertion.authenticatorData,
            clientDataJson: clientDataJson,
            signature: assertion.signature
        )
    }
}

private func makeAutoFillPasskeyFixture(
    rpId: String,
    itemId: String,
    itemName: String,
    reprompt: UInt8? = nil
) throws -> AutoFillPasskeyFixture {
    let seedClientData = Data(#"{"type":"webauthn.create","challenge":"c2VlZA","origin":"https://\#(rpId)","crossOrigin":false}"#.utf8)
    let created = try RealCoffeeCore.createPasskeyCredential(
        FfiCreatePasskeyRequest(
            rpId: rpId,
            rpName: itemName,
            userHandle: Data("handle-\(itemId)".utf8),
            userName: "alice",
            userDisplayName: nil,
            clientData: .json(clientDataJson: seedClientData),
            pubKeyCredParams: [-7],
            discoverable: true,
            userVerified: false,
            creationDate: "2026-12-05T00:00:00Z",
            targetItemId: nil,
            itemName: itemName,
            excludeCredentialIds: []
        )
    )
    var item = makeAutoFillLogin(
        id: itemId,
        name: itemName,
        username: "alice",
        uris: [("https://\(rpId)", nil)],
        reprompt: reprompt
    )
    item.login?.fido2Credentials = [created.credential]
    let clientDataJson = Data(#"{"type":"webauthn.get","challenge":"YXNzZXJ0","origin":"https://\#(rpId)","crossOrigin":false}"#.utf8)
    return AutoFillPasskeyFixture(
        rpId: rpId,
        item: item,
        created: created,
        clientDataJson: clientDataJson,
        clientDataHash: Data(SHA256.hash(data: clientDataJson))
    )
}

private let oneTimeCodeTimestamp: UInt64 = 1_765_000_000

@available(macOS 15.0, *)
private func makeOneTimeCodeRequest(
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
private func makeFixedClockViewModel(store: VaultStore) -> AutoFillViewModel {
    AutoFillViewModel(
        store: store,
        clock: VaultStoreClock(
            now: { Date(timeIntervalSince1970: TimeInterval(oneTimeCodeTimestamp)) },
            sleep: VaultStoreClock.live.sleep
        )
    )
}

private let orphanRpId = "orphan.example"
private let orphanUserHandle = Data("orphan-handle".utf8)
private let orphanClientDataHash = Data(SHA256.hash(data: Data(#"{"type":"webauthn.create","challenge":"b3JwaGFu","origin":"https://orphan.example","crossOrigin":false}"#.utf8)))
private let orphanService = ASCredentialServiceIdentifier(identifier: orphanRpId, type: .domain)

enum AutoFillRegistrationEnding: String, CaseIterable, Sendable {
    case userCancel
    case newRequest
    case taskCancel
}

private func orphanRegistrationRequest() -> ASPasskeyCredentialRequest {
    ASPasskeyCredentialRequest(
        credentialIdentity: ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: orphanRpId,
            userName: "alice",
            credentialID: Data(),
            userHandle: orphanUserHandle,
            recordIdentifier: nil
        ),
        clientDataHash: orphanClientDataHash,
        userVerificationPreference: .discouraged,
        supportedAlgorithms: [.ES256]
    )
}

private func orphanAssertionParameters() -> AutoFillPasskeyRequestParameters {
    AutoFillPasskeyRequestParameters(
        relyingPartyIdentifier: orphanRpId,
        clientDataHash: orphanClientDataHash,
        userVerificationPreference: .discouraged,
        allowedCredentials: []
    )
}

private func orphanPasskeys(in engine: AutoFillMockVaultEngine) throws -> [FfiVaultPasskeyEntry] {
    try RealCoffeeCore.findMatchingPasskeys(engine.storedItems, rpId: orphanRpId, allowCredentialIds: [])
}

@MainActor
private func unlockedRegistration(
    _ harness: AutoFillTestHarness,
    existingItem: FfiVaultItem? = nil
) async throws -> (viewModel: AutoFillViewModel, responder: MockExtensionResponder, gate: AutoFillCallGate, task: Task<Void, Never>) {
    harness.engine.storedItems = existingItem.map { [$0] } ?? []
    try await harness.store.bootstrap()
    try await harness.store.unlockWithBiometrics()
    let responder = MockExtensionResponder()
    let viewModel = AutoFillViewModel(store: harness.store)
    await viewModel.prepare(
        serviceIdentifiers: [orphanService],
        passkeyRegistrationRequest: orphanRegistrationRequest(),
        responder: responder
    )
    let gate = AutoFillCallGate()
    harness.engine.createPasskeyGate = gate
    let task = Task { @MainActor in
        if let existingItem {
            await viewModel.registerPasskey(onExistingItem: existingItem, responder: responder)
        } else {
            await viewModel.registerPasskeyAsNewLogin(responder: responder)
        }
    }
    try await gate.waitUntilEntered()
    return (viewModel, responder, gate, task)
}

@Suite
struct AutoFillExtensionTests {
    @Test
    @MainActor
    func misconfiguredAppGroupFailsEveryRequestWithAnErrorResult() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: false)
        defer { harness.cleanup() }
        let failure = "App Group container is unavailable."
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, configurationFailure: failure)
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
        #expect(harness.store.status == .signedOut)
    }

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

    @Test(arguments: [false, true])
    @MainActor
    func anApiCredentialIsAbsentFromEveryAutoFillListWhileAPlainLoginBesideItStays(oneTimeCodeMode: Bool) async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let passkey = try makeAutoFillPasskeyFixture(rpId: "example.com", itemId: "api-1", itemName: "API Key")
        var api = passkey.item
        api.login?.totp = "GEZDGNBVGY3TQOJQ"
        api.isApiCredential = true
        let plain = makeAutoFillLogin(
            id: "plain-1",
            name: "Plain",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://example.com", nil)]
        )
        let otherApi = makeAutoFillLogin(
            id: "api-2",
            name: "Other API Key",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://elsewhere.example", nil)],
            isApiCredential: true
        )
        harness.engine.storedItems = [api, plain, otherApi]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let passkeyParameters = AutoFillPasskeyRequestParameters(
            relyingPartyIdentifier: "example.com",
            clientDataHash: passkey.clientDataHash,
            userVerificationPreference: .preferred,
            allowedCredentials: []
        )
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "example.com", type: .domain)],
            passkeyParameters: oneTimeCodeMode ? nil : passkeyParameters,
            oneTimeCodeTarget: oneTimeCodeMode ? .list : nil,
            responder: responder
        )

        #expect(harness.store.status == .unlocked)
        #expect(viewModel.activeLoginItems.map(\.id) == ["plain-1"])
        #expect(viewModel.matchedItems.map(\.id) == ["plain-1"])
        #expect(viewModel.otherItems.isEmpty)
        #expect(viewModel.searchResultItems.map(\.id) == ["plain-1"])
        viewModel.searchQuery = "API"
        #expect(viewModel.searchResultItems.isEmpty)
        #expect(viewModel.matchingPasskeys.isEmpty)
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

        await viewModel.select(login, responder: responder)?.value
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
        #expect(capabilities["ProvidesPasskeys"] as? Bool == true)
        #expect(capabilities["ShowsConfigurationUI"] == nil)
        #expect(attributes["ASCredentialProviderExtensionShowsConfigurationUI"] as? Bool == false)
    }

    @Test
    @MainActor
    func providePasskeyWithoutUserInteractionHandlesLockedMissingRepromptAndUnlockedAssertion() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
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
        let bankSeedClientData = Data(#"{"type":"webauthn.create","challenge":"Y2hhbGxlbmdl","origin":"https://bank.example","crossOrigin":false}"#.utf8)
        let repromptPasskey = try RealCoffeeCore.createPasskeyCredential(
            FfiCreatePasskeyRequest(
                rpId: "bank.example",
                rpName: "Bank",
                userHandle: Data("user-alice".utf8),
                userName: "alice",
                userDisplayName: "Alice",
                clientData: .json(clientDataJson: bankSeedClientData),
                pubKeyCredParams: [-7],
                discoverable: true,
                userVerified: true,
                creationDate: "2026-12-05T00:00:00Z",
                targetItemId: nil,
                itemName: "Bank",
                excludeCredentialIds: []
            )
        )

        var ghItem = makeAutoFillLogin(id: "gh-1", name: "GitHub", username: "octocat", uris: [("https://github.com", nil)])
        ghItem.login?.fido2Credentials = [createdPasskey.credential]
        var bankItem = makeAutoFillLogin(id: "bank-1", name: "Bank", username: "alice", uris: [("https://bank.example", nil)], reprompt: 1)
        bankItem.login?.fido2Credentials = [repromptPasskey.credential]
        harness.engine.storedItems = [ghItem, bankItem]

        let assertClientDataJson = Data(#"{"type":"webauthn.get","challenge":"YXNzZXJ0","origin":"https://github.com","crossOrigin":false}"#.utf8)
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

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.provideCredentialWithoutUserInteraction(for: ghRequest)
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)

        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        controller.provideCredentialWithoutUserInteraction(for: ghRequest)
        await controller.assertionTask?.value

        #expect(responder.completedPasskeyAssertions.count == 1)
        let assertion = try #require(responder.completedPasskeyAssertions.first)
        #expect(assertion.relyingParty == "github.com")
        #expect(assertion.credentialID == createdPasskey.credentialIdRaw)
        #expect(assertion.userHandle == Data("user-octocat".utf8))
        #expect(assertion.clientDataHash == assertClientDataHash)
        try RealCoffeeCore.verifyPasskeySignature(
            publicKeyCose: createdPasskey.publicKeyCose,
            authenticatorData: assertion.authenticatorData,
            clientDataJson: assertClientDataJson,
            signature: assertion.signature
        )
        #expect(harness.store.frecency["gh-1"]?.useCount == 1)

        let bankIdentity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "bank.example",
            userName: "alice",
            credentialID: repromptPasskey.credentialIdRaw,
            userHandle: Data("user-alice".utf8),
            recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: "bank-1",
                credentialIdRaw: repromptPasskey.credentialIdRaw
            )
        )
        let bankRequest = ASPasskeyCredentialRequest(
            credentialIdentity: bankIdentity,
            clientDataHash: assertClientDataHash,
            userVerificationPreference: .required,
            supportedAlgorithms: [ASCOSEAlgorithmIdentifier]()
        )
        controller.provideCredentialWithoutUserInteraction(for: bankRequest)
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)

        let missingIdentity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "missing.example",
            userName: "nobody",
            credentialID: Data([0xAA, 0xBB, 0xCC]),
            userHandle: Data("nobody".utf8),
            recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: "missing-1",
                credentialIdRaw: Data([0xAA, 0xBB, 0xCC])
            )
        )
        let missingRequest = ASPasskeyCredentialRequest(
            credentialIdentity: missingIdentity,
            clientDataHash: assertClientDataHash,
            userVerificationPreference: .preferred,
            supportedAlgorithms: [ASCOSEAlgorithmIdentifier]()
        )
        controller.provideCredentialWithoutUserInteraction(for: missingRequest)
        await controller.assertionTask?.value
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.credentialIdentityNotFound.rawValue)
    }

    @Test
    @MainActor
    func prepareInterfaceToProvidePasskeyAssertionAndCredentialListSelectionWorkAfterUnlock() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }

        let seedClientData = Data(#"{"type":"webauthn.create","challenge":"Y2hhbGxlbmdl","origin":"https://example.com","crossOrigin":false}"#.utf8)
        let passkeyOne = try RealCoffeeCore.createPasskeyCredential(
            FfiCreatePasskeyRequest(
                rpId: "example.com",
                rpName: "Example",
                userHandle: Data("u1".utf8),
                userName: "alice",
                userDisplayName: "Alice",
                clientData: .json(clientDataJson: seedClientData),
                pubKeyCredParams: [-7],
                discoverable: true,
                userVerified: true,
                creationDate: "2026-12-05T00:00:00Z",
                targetItemId: nil,
                itemName: "Example Alice",
                excludeCredentialIds: []
            )
        )
        let passkeyTwo = try RealCoffeeCore.createPasskeyCredential(
            FfiCreatePasskeyRequest(
                rpId: "example.com",
                rpName: "Example",
                userHandle: Data("u2".utf8),
                userName: "bob",
                userDisplayName: "Bob",
                clientData: .json(clientDataJson: seedClientData),
                pubKeyCredParams: [-8],
                discoverable: true,
                userVerified: true,
                creationDate: "2026-12-05T00:00:00Z",
                targetItemId: nil,
                itemName: "Example Bob",
                excludeCredentialIds: []
            )
        )

        var item1 = makeAutoFillLogin(id: "ex-1", name: "Example Alice", username: "alice", uris: [("https://example.com", nil)])
        item1.login?.fido2Credentials = [passkeyOne.credential]
        var item2 = makeAutoFillLogin(id: "ex-2", name: "Example Bob", username: "bob", uris: [("https://example.com", nil)])
        item2.login?.fido2Credentials = [passkeyTwo.credential]
        harness.engine.storedItems = [item1, item2]

        let assertClientDataJson = Data(#"{"type":"webauthn.get","challenge":"cGlja2Vy","origin":"https://example.com","crossOrigin":false}"#.utf8)
        let assertClientDataHash = Data(SHA256.hash(data: assertClientDataJson))

        let identity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "example.com",
            userName: "alice",
            credentialID: passkeyOne.credentialIdRaw,
            userHandle: Data("u1".utf8),
            recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                itemId: "ex-1",
                credentialIdRaw: passkeyOne.credentialIdRaw
            )
        )
        let request = ASPasskeyCredentialRequest(
            credentialIdentity: identity,
            clientDataHash: assertClientDataHash,
            userVerificationPreference: .preferred,
            supportedAlgorithms: [ASCOSEAlgorithmIdentifier]()
        )

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value

        #expect(harness.store.status == .unlocked)
        #expect(responder.completedPasskeyAssertions.count == 1)
        let assertion = try #require(responder.completedPasskeyAssertions.first)
        try RealCoffeeCore.verifyPasskeySignature(
            publicKeyCose: passkeyOne.publicKeyCose,
            authenticatorData: assertion.authenticatorData,
            clientDataJson: assertClientDataJson,
            signature: assertion.signature
        )

        let listParams = AutoFillPasskeyRequestParameters(
            relyingPartyIdentifier: "example.com",
            clientDataHash: assertClientDataHash,
            userVerificationPreference: .preferred,
            allowedCredentials: [passkeyTwo.credentialIdRaw]
        )
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "example.com", type: .domain)],
            passkeyParameters: listParams,
            responder: responder
        )

        #expect(viewModel.matchingPasskeys.count == 1)
        #expect(viewModel.matchingPasskeys.first?.itemId == "ex-2")
        let selectedEntry = try #require(viewModel.matchingPasskeys.first)
        await viewModel.selectPasskey(selectedEntry, responder: responder)

        #expect(responder.completedPasskeyAssertions.count == 2)
        let secondAssertion = try #require(responder.completedPasskeyAssertions.last)
        #expect(secondAssertion.credentialID == passkeyTwo.credentialIdRaw)
        try RealCoffeeCore.verifyPasskeySignature(
            publicKeyCose: passkeyTwo.publicKeyCose,
            authenticatorData: secondAssertion.authenticatorData,
            clientDataJson: assertClientDataJson,
            signature: secondAssertion.signature
        )
    }

    @Test
    @MainActor
    func prepareInterfaceForPasskeyRegistrationCreatesNewAndAttachedPasskeysAndRejectsExcluded() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }

        let existingLogin = makeAutoFillLogin(
            id: "gh-login",
            name: "GitHub Existing",
            username: "octocat",
            password: "Password!1",
            uris: [("https://github.com", nil)]
        )
        harness.engine.storedItems = [existingLogin]

        let createClientDataJson = Data(#"{"type":"webauthn.create","challenge":"cmVnaXN0ZXI","origin":"https://github.com","crossOrigin":false}"#.utf8)
        let createClientDataHash = Data(SHA256.hash(data: createClientDataJson))
        let regIdentity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "github.com",
            userName: "octocat",
            credentialID: Data(),
            userHandle: Data("user-handle-99".utf8),
            recordIdentifier: nil
        )
        let regRequest = ASPasskeyCredentialRequest(
            credentialIdentity: regIdentity,
            clientDataHash: createClientDataHash,
            userVerificationPreference: .required,
            supportedAlgorithms: [.ES256, ASCOSEAlgorithmIdentifier(rawValue: -8)]
        )

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterface(forPasskeyRegistration: regRequest)
        await controller.prepareTask?.value

        #expect(harness.store.status == .unlocked)
        #expect(responder.completedPasskeyRegistrations.isEmpty)
        #expect(viewModel.isPasskeyRegistrationMode)
        #expect(viewModel.passkeyRegistrationRpId == "github.com")
        #expect(viewModel.passkeyRegistrationUserName == "octocat")
        #expect(viewModel.matchedItems.map(\.id) == ["gh-login"])

        await viewModel.registerPasskey(onExistingItem: existingLogin, responder: responder)
        #expect(responder.completedPasskeyRegistrations.count == 1)
        let attachedCred = try #require(responder.completedPasskeyRegistrations.first)
        #expect(attachedCred.relyingParty == "github.com")
        #expect(attachedCred.clientDataHash == createClientDataHash)
        #expect(!attachedCred.credentialID.isEmpty)
        #expect(!attachedCred.attestationObject.isEmpty)
        let updatedExisting = try #require(harness.store.items.first(where: { $0.id == "gh-login" }))
        #expect(updatedExisting.login?.password == "Password!1")
        #expect(updatedExisting.login?.fido2Credentials.count == 1)

        let newSiteIdentity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "passkeys.example",
            userName: "alice@passkeys.example",
            credentialID: Data(),
            userHandle: Data("user-new".utf8),
            recordIdentifier: nil
        )
        let newSiteRequest = ASPasskeyCredentialRequest(
            credentialIdentity: newSiteIdentity,
            clientDataHash: createClientDataHash,
            userVerificationPreference: .preferred,
            supportedAlgorithms: [.ES256]
        )
        controller.prepareInterface(forPasskeyRegistration: newSiteRequest)
        await controller.prepareTask?.value
        viewModel.passkeyItemName = "Passkeys Example Account"
        await viewModel.registerPasskeyAsNewLogin(responder: responder)

        #expect(responder.completedPasskeyRegistrations.count == 2)
        let createdItem = try #require(harness.store.items.first(where: { $0.name == "Passkeys Example Account" }))
        #expect(createdItem.login?.fido2Credentials.count == 1)
        #expect(createdItem.login?.fido2Credentials.first?.rpId == "passkeys.example")

        let assertParams = AutoFillPasskeyRequestParameters(
            relyingPartyIdentifier: "passkeys.example",
            clientDataHash: createClientDataHash,
            userVerificationPreference: .preferred,
            allowedCredentials: []
        )
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "passkeys.example", type: .domain)],
            passkeyParameters: assertParams,
            responder: responder
        )
        #expect(viewModel.matchingPasskeys.count == 1)

        let newCredIdRaw = try #require(responder.completedPasskeyRegistrations.last?.credentialID)
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "passkeys.example", type: .domain)],
            passkeyRegistrationRequest: newSiteRequest,
            excludedCredentialIds: [newCredIdRaw],
            responder: responder
        )
        await viewModel.registerPasskeyAsNewLogin(responder: responder)
        #expect(responder.completedPasskeyRegistrations.count == 2)
        #expect(!responder.cancelledErrors.isEmpty)
        if #available(macOS 15.0, *) {
            #expect(responder.cancelledErrors.last?.code == ASExtensionError.matchedExcludedCredential.rawValue)
        }
    }

    @Test
    @MainActor
    func repromptPasskeyNeedsAMasterPasswordVerificationInEveryRequest() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "bank.example", itemId: "bank-1", itemName: "Bank", reprompt: 1)
        harness.engine.storedItems = [fixture.item]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(harness.biometrics.callCount == 1)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        await viewModel.confirmPendingPasskeyAssertion(responder: responder)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(harness.biometrics.authenticateCallCount == 0)

        viewModel.masterPassword = "WrongPassword"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(viewModel.errorMessage == "Invalid master password")
        #expect(harness.store.status == .unlocked)

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 1)
        let assertion = try #require(responder.completedPasskeyAssertions.first)
        try fixture.verifySignature(of: assertion)
        #expect(userVerifiedFlag(assertion.authenticatorData))
        #expect(harness.engine.lastAssertPasskeyRequest?.userVerified == true)
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(!viewModel.isPasskeyAssertionPromptMode)

        controller.prepareInterfaceToProvideCredential(for: fixture.request(.discouraged))
        await controller.prepareTask?.value
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        await viewModel.confirmPendingPasskeyAssertion(responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 1)

        let listParams = AutoFillPasskeyRequestParameters(
            relyingPartyIdentifier: fixture.rpId,
            clientDataHash: fixture.clientDataHash,
            userVerificationPreference: .discouraged,
            allowedCredentials: []
        )
        await viewModel.prepare(
            serviceIdentifiers: [fixture.serviceIdentifier],
            passkeyParameters: listParams,
            responder: responder
        )
        #expect(viewModel.masterPasswordPrompt == nil)
        let entry = try #require(viewModel.matchingPasskeys.first)
        await viewModel.selectPasskey(entry, responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        controller.provideCredentialWithoutUserInteraction(for: fixture.request(.discouraged))
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)
        #expect(harness.engine.verifyMasterPasswordCallCount == 2)
    }

    @Test
    @MainActor
    func selectingARepromptLoginNeedsAMasterPasswordVerificationInEveryRequest() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [bank]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let services = [ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain)]

        await viewModel.prepare(serviceIdentifiers: services, responder: responder)
        await viewModel.select(bank, responder: responder)?.value
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        viewModel.masterPassword = "WrongPassword"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.errorMessage == "Invalid master password")
        #expect(harness.store.status == .unlocked)

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.map(\.password) == ["BankPassword"])
        #expect(harness.pasteboard.string(forType: .string) != nil)
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(viewModel.masterPassword.isEmpty)

        await viewModel.prepare(serviceIdentifiers: services, responder: responder)
        await viewModel.select(bank, responder: responder)?.value
        #expect(responder.completedCredentials.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.provideCredentialWithoutUserInteraction(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: services[0],
                    user: "alice",
                    recordIdentifier: "bank-1"
                )
            )
        )
        #expect(responder.completedCredentials.count == 1)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(harness.engine.verifyMasterPasswordCallCount == 2)
    }

    @Test
    @MainActor
    func onlyAMasterPasswordUnlockInTheSameRequestReleasesARepromptLogin() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [bank]
        let request = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain),
                user: "alice",
                recordIdentifier: "bank-1"
            )
        )

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(harness.biometrics.callCount == 1)
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.map(\.password) == ["BankPassword"])

        try await harness.store.lock()
        harness.biometrics.nextResult = .failure(.cancelled)
        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value
        #expect(harness.store.status == .locked)
        #expect(responder.completedCredentials.count == 1)

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.unlockWithPassword(responder: responder)
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedCredentials.count == 2)
        #expect(viewModel.masterPasswordPrompt == nil)

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value
        #expect(responder.completedCredentials.count == 2)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
    }

    @Test
    @MainActor
    func requiredUserVerificationRunsAFreshCheckWhenTheRequestHadNone() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "github.com", itemId: "gh-1", itemName: "GitHub")
        harness.engine.storedItems = [fixture.item]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        await controller.prepareTask?.value
        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(responder.completedPasskeyAssertions.count == 1)
        let verified = try #require(responder.completedPasskeyAssertions.last)
        try fixture.verifySignature(of: verified)
        #expect(userVerifiedFlag(verified.authenticatorData))
        #expect(harness.engine.lastAssertPasskeyRequest?.userVerified == true)

        harness.biometrics.nextResult = .failure(.cancelled)
        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        await controller.prepareTask?.value
        #expect(harness.biometrics.authenticateCallCount == 2)
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "GitHub")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 2)
        #expect(userVerifiedFlag(try #require(responder.completedPasskeyAssertions.last).authenticatorData))

        harness.biometrics.nextResult = .success(())
        controller.prepareInterfaceToProvideCredential(for: fixture.request(.discouraged))
        await controller.prepareTask?.value
        #expect(harness.biometrics.authenticateCallCount == 2)
        #expect(responder.completedPasskeyAssertions.count == 3)
        let unverified = try #require(responder.completedPasskeyAssertions.last)
        try fixture.verifySignature(of: unverified)
        #expect(!userVerifiedFlag(unverified.authenticatorData))
        #expect(harness.engine.lastAssertPasskeyRequest?.userVerified == false)

        harness.biometrics.available = false
        controller.prepareInterfaceToProvideCredential(for: fixture.request(.preferred))
        await controller.prepareTask?.value
        #expect(harness.biometrics.authenticateCallCount == 2)
        #expect(responder.completedPasskeyAssertions.count == 3)
        #expect(viewModel.masterPasswordPrompt?.itemName == "GitHub")
    }

    @Test
    @MainActor
    func nonInteractivePasskeyRequestsRejectRequiredAndSignPreferredWithoutUserVerification() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "github.com", itemId: "gh-1", itemName: "GitHub")
        harness.engine.storedItems = [fixture.item]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.provideCredentialWithoutUserInteraction(for: fixture.request(.required))
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)

        controller.provideCredentialWithoutUserInteraction(for: fixture.request(.preferred))
        await controller.assertionTask?.value
        #expect(responder.completedPasskeyAssertions.count == 1)
        let assertion = try #require(responder.completedPasskeyAssertions.first)
        try fixture.verifySignature(of: assertion)
        #expect(!userVerifiedFlag(assertion.authenticatorData))
        #expect(harness.engine.lastAssertPasskeyRequest?.userVerified == false)
        #expect(harness.biometrics.authenticateCallCount == 0)
    }

    @Test
    @MainActor
    func anUnlockInTheSameRequestCountsAsUserVerification() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "github.com", itemId: "gh-1", itemName: "GitHub")
        harness.engine.storedItems = [fixture.item]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        await controller.prepareTask?.value
        #expect(harness.biometrics.callCount == 1)
        #expect(harness.biometrics.authenticateCallCount == 0)
        #expect(responder.completedPasskeyAssertions.count == 1)
        let afterBiometricUnlock = try #require(responder.completedPasskeyAssertions.last)
        try fixture.verifySignature(of: afterBiometricUnlock)
        #expect(userVerifiedFlag(afterBiometricUnlock.authenticatorData))

        try await harness.store.lock()
        harness.biometrics.nextResult = .failure(.cancelled)
        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        await controller.prepareTask?.value
        #expect(harness.store.status == .locked)
        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.unlockWithPassword(responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 2)
        #expect(userVerifiedFlag(try #require(responder.completedPasskeyAssertions.last).authenticatorData))
        #expect(harness.biometrics.authenticateCallCount == 0)
    }

    @Test
    @MainActor
    func passkeyRegistrationReportsUserVerificationOnlyWhenItHappened() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let createClientDataJson = Data(#"{"type":"webauthn.create","challenge":"dXY","origin":"https://passkeys.example","crossOrigin":false}"#.utf8)
        func registration(
            _ preference: ASAuthorizationPublicKeyCredentialUserVerificationPreference,
            userName: String
        ) -> ASPasskeyCredentialRequest {
            ASPasskeyCredentialRequest(
                credentialIdentity: ASPasskeyCredentialIdentity(
                    relyingPartyIdentifier: "passkeys.example",
                    userName: userName,
                    credentialID: Data(),
                    userHandle: Data(userName.utf8),
                    recordIdentifier: nil
                ),
                clientDataHash: Data(SHA256.hash(data: createClientDataJson)),
                userVerificationPreference: preference,
                supportedAlgorithms: [.ES256]
            )
        }

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterface(forPasskeyRegistration: registration(.required, userName: "first"))
        await controller.prepareTask?.value
        await viewModel.registerPasskeyAsNewLogin(responder: responder)
        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(responder.completedPasskeyRegistrations.count == 1)
        #expect(harness.engine.lastCreatePasskeyRequest?.userVerified == true)

        controller.prepareInterface(forPasskeyRegistration: registration(.discouraged, userName: "second"))
        await controller.prepareTask?.value
        await viewModel.registerPasskeyAsNewLogin(responder: responder)
        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(responder.completedPasskeyRegistrations.count == 2)
        #expect(harness.engine.lastCreatePasskeyRequest?.userVerified == false)
    }

    @Test
    @MainActor
    func cancelDuringMasterPasswordVerificationReleasesNothingFromARepromptLogin() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [bank]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain)],
            responder: responder
        )
        await viewModel.select(bank, responder: responder)?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.verifyGate = gate
        viewModel.masterPassword = "MasterPassword!2026"
        let verifying = Task { await viewModel.verifyMasterPassword(responder: responder) }
        try await gate.waitUntilEntered()
        viewModel.cancel(responder: responder)
        gate.open()
        await verifying.value

        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(harness.store.frecency["bank-1"] == nil)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(viewModel.masterPassword.isEmpty)
    }

    @Test
    @MainActor
    func cancelDuringMasterPasswordVerificationSignsNoPasskeyAssertion() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "bank.example", itemId: "bank-1", itemName: "Bank", reprompt: 1)
        harness.engine.storedItems = [fixture.item]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        await controller.prepareTask?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.verifyGate = gate
        viewModel.masterPassword = "MasterPassword!2026"
        let verifying = Task { await viewModel.verifyMasterPassword(responder: responder) }
        try await gate.waitUntilEntered()
        viewModel.cancel(responder: responder)
        gate.open()
        await verifying.value

        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(harness.engine.lastAssertPasskeyRequest == nil)
        #expect(harness.store.frecency["bank-1"] == nil)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
        #expect(viewModel.masterPasswordPrompt == nil)
    }

    @Test
    @MainActor
    func cancelDuringTheBiometricUserVerificationCheckSignsNoPasskeyAssertion() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "github.com", itemId: "gh-1", itemName: "GitHub")
        harness.engine.storedItems = [fixture.item]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.biometrics.authenticateGate = gate
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        try await gate.waitUntilEntered()
        viewModel.cancel(responder: responder)
        gate.open()
        await controller.prepareTask?.value

        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(harness.engine.lastAssertPasskeyRequest == nil)
        #expect(harness.store.frecency["gh-1"] == nil)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
        #expect(viewModel.masterPasswordPrompt == nil)
    }

    @Test
    @MainActor
    func cancelWhileTheStoreBootstrapsStopsTheRequestBeforeAnyUnlock() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeAutoFillLogin(id: "gh-1", name: "GitHub", uris: [("https://github.com", nil)]),
        ]

        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.profileGate = gate
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "github.com", type: .domain),
                    user: "octocat",
                    recordIdentifier: "gh-1"
                )
            )
        )
        try await gate.waitUntilEntered()
        viewModel.cancel(responder: responder)
        gate.open()
        await controller.prepareTask?.value

        #expect(harness.biometrics.callCount == 0)
        #expect(harness.store.status == .locked)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.store.frecency["gh-1"] == nil)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func anUnlockedLoginWithoutRepromptGetsTheCurrentCodeWithoutInteraction() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let github = makeAutoFillLogin(
            id: "gh-1",
            name: "GitHub",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://github.com", nil)]
        )
        harness.engine.storedItems = [github]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.provideCredentialWithoutUserInteraction(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "github.com")
        )

        let expected = try #require(try harness.store.totpCode(for: github, timestampSecs: oneTimeCodeTimestamp))
        #expect(responder.completedOneTimeCodes == [expected.code])
        #expect(responder.cancelledErrors.isEmpty)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aOneTimeCodePassesOnlyTheUnlockAndRepromptGatesOfAPassword() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let github = makeAutoFillLogin(
            id: "gh-1",
            name: "GitHub",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://github.com", nil)]
        )
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [github, bank]

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        try await harness.store.bootstrap()
        #expect(harness.store.status == .locked)
        controller.provideCredentialWithoutUserInteraction(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "github.com")
        )
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userInteractionRequired.rawValue])

        try await harness.store.unlockWithBiometrics()
        controller.provideCredentialWithoutUserInteraction(for: makeOneTimeCodeRequest(recordIdentifier: "bank-1"))
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)
        #expect(viewModel.masterPasswordPrompt == nil)

        controller.prepareInterfaceToProvideCredential(for: makeOneTimeCodeRequest(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        viewModel.masterPassword = "WrongPassword"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.errorMessage == "Invalid master password")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        let expected = try #require(try harness.store.totpCode(for: bank, timestampSecs: oneTimeCodeTimestamp))
        #expect(responder.completedOneTimeCodes == [expected.code])
        #expect(viewModel.masterPasswordPrompt == nil)

        controller.prepareInterfaceToProvideCredential(for: makeOneTimeCodeRequest(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(responder.completedOneTimeCodes.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(harness.engine.verifyMasterPasswordCallCount == 2)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aLockWhileAOneTimeCodeRequestIsPendingReleasesNoCode() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let github = makeAutoFillLogin(
            id: "gh-1",
            name: "GitHub",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://github.com", nil)]
        )
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [github, bank]

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(for: makeOneTimeCodeRequest(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        let gate = AutoFillCallGate()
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

        controller.prepareOneTimeCodeCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)]
        )
        await controller.prepareTask?.value
        #expect(viewModel.matchedItems.map(\.id) == ["gh-1"])
        try await harness.store.lock()
        await viewModel.select(github, responder: responder)?.value
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.last?.code == ASExtensionError.userInteractionRequired.rawValue)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aOneTimeCodeRequestForNoItemWithATotpSecretIsNotFound() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [("https://github.com", nil)]
            ),
            makeAutoFillLogin(id: "plain-1", name: "Plain", uris: [("https://github.com", nil)]),
        ]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        let recordIdentifiers: [String?] = ["missing", "plain-1", nil]
        for recordIdentifier in recordIdentifiers {
            let request = makeOneTimeCodeRequest(recordIdentifier: recordIdentifier, host: "github.com")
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
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func theOneTimeCodeListShowsOnlyLoginsWithATotpSecretAndChoosingOneFillsItsCode() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let github = makeAutoFillLogin(
            id: "gh-1",
            name: "GitHub",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://github.com", nil)]
        )
        let plain = makeAutoFillLogin(
            id: "plain-1",
            name: "Plain",
            password: "PlainPassword",
            uris: [("https://github.com", nil)]
        )
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [github, plain, bank]

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareOneTimeCodeCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)]
        )
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(Set(viewModel.activeLoginItems.map(\.id)) == ["gh-1", "bank-1"])
        #expect(viewModel.matchedItems.map(\.id) == ["gh-1"])
        #expect(viewModel.otherItems.map(\.id) == ["bank-1"])
        viewModel.searchQuery = "Plain"
        #expect(viewModel.searchResultItems.isEmpty)
        viewModel.searchQuery = ""

        await viewModel.select(bank, responder: responder)?.value
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        await viewModel.select(github, responder: responder)?.value
        let expected = try #require(try harness.store.totpCode(for: github, timestampSecs: oneTimeCodeTimestamp))
        #expect(responder.completedOneTimeCodes == [expected.code])
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)

        controller.provideCredentialWithoutUserInteraction(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "github.com", type: .domain),
                    user: "octocat",
                    recordIdentifier: "plain-1"
                )
            )
        )
        #expect(responder.completedCredentials.map(\.password) == ["PlainPassword"])
        #expect(responder.completedOneTimeCodes.count == 1)
    }

    @Test
    @MainActor
    func aPasswordIdentityForAServiceTheItemNoLongerHasIsNotFoundWithoutInteraction() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                password: "MovedPassword",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [("https://new.example", nil)]
            ),
            makeAutoFillLogin(
                id: "bank-1",
                name: "Bank",
                password: "BankPassword",
                uris: [("https://new-bank.example", nil)],
                reprompt: 1
            ),
        ]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        let staleServices: [(ASCredentialServiceIdentifier, String)] = [
            (ASCredentialServiceIdentifier(identifier: "old.example", type: .domain), "gh-1"),
            (ASCredentialServiceIdentifier(identifier: "https://new.example", type: .URL), "gh-1"),
            (ASCredentialServiceIdentifier(identifier: "old-bank.example", type: .domain), "bank-1"),
        ]
        for (service, recordIdentifier) in staleServices {
            controller.provideCredentialWithoutUserInteraction(
                for: ASPasswordCredentialRequest(
                    credentialIdentity: ASPasswordCredentialIdentity(
                        serviceIdentifier: service,
                        user: "octocat",
                        recordIdentifier: recordIdentifier
                    )
                )
            )
        }

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == Array(
            repeating: ASExtensionError.credentialIdentityNotFound.rawValue,
            count: 3
        ))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(harness.store.frecency["gh-1"] == nil)

        controller.provideCredentialWithoutUserInteraction(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "new.example", type: .domain),
                    user: "octocat",
                    recordIdentifier: "gh-1"
                )
            )
        )
        #expect(responder.completedCredentials.map(\.password) == ["MovedPassword"])
    }

    @Test
    @MainActor
    func aPasswordIdentityForAServiceTheItemNoLongerHasIsNotFoundAfterUnlock() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                password: "MovedPassword",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [("https://new.example", nil)]
            ),
        ]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "old.example", type: .domain),
                    user: "octocat",
                    recordIdentifier: "gh-1"
                )
            )
        )
        await controller.prepareTask?.value

        #expect(harness.store.status == .unlocked)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.credentialIdentityNotFound.rawValue])
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(viewModel.pendingRecordId == nil)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(harness.store.frecency["gh-1"] == nil)
    }

    @Test
    @MainActor
    func aSyncThatMovesARepromptLoginWhileItsRecordRequestIsPendingReleasesNoPassword() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [bank]

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(
            for: ASPasswordCredentialRequest(
                credentialIdentity: ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain),
                    user: "alice",
                    recordIdentifier: "bank-1"
                )
            )
        )
        await controller.prepareTask?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        var moved = bank
        moved.login?.uris = [FfiVaultLoginUri(uri: "https://other-bank.example", matchType: nil)]
        harness.engine.storedItems = [moved]
        try await harness.store.sync()
        #expect(harness.store.items.first?.login?.uris.first?.uri == "https://other-bank.example")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.credentialIdentityNotFound.rawValue])
        #expect(harness.pasteboard.string(forType: .string) == nil)

        await viewModel.prepare(
            serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "unrelated.example", type: .domain)],
            responder: responder
        )
        await viewModel.select(moved, responder: responder)?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedCredentials.map(\.password) == ["BankPassword"])
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aOneTimeCodeIdentityForAServiceTheItemNoLongerHasIsNotFoundWithoutInteraction() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let github = makeAutoFillLogin(
            id: "gh-1",
            name: "GitHub",
            totp: "GEZDGNBVGY3TQOJQ",
            uris: [("https://new.example", nil)]
        )
        harness.engine.storedItems = [
            github,
            makeAutoFillLogin(
                id: "bank-1",
                name: "Bank",
                totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
                uris: [("https://new-bank.example", nil)],
                reprompt: 1
            ),
        ]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.provideCredentialWithoutUserInteraction(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "old.example")
        )
        controller.provideCredentialWithoutUserInteraction(
            for: makeOneTimeCodeRequest(recordIdentifier: "bank-1", host: "old-bank.example")
        )

        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == Array(
            repeating: ASExtensionError.credentialIdentityNotFound.rawValue,
            count: 2
        ))
        #expect(harness.store.frecency["gh-1"] == nil)

        controller.provideCredentialWithoutUserInteraction(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "new.example")
        )
        let expected = try #require(try harness.store.totpCode(for: github, timestampSecs: oneTimeCodeTimestamp))
        #expect(responder.completedOneTimeCodes == [expected.code])
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aOneTimeCodeIdentityForAServiceTheItemNoLongerHasIsNotFoundAfterUnlock() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [("https://new.example", nil)]
            ),
        ]

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "old.example")
        )
        await controller.prepareTask?.value

        #expect(harness.store.status == .unlocked)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.credentialIdentityNotFound.rawValue])
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(harness.store.frecency["gh-1"] == nil)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aSyncThatMovesARepromptLoginWhileItsOneTimeCodeRequestIsPendingReleasesNoCode() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let bank = makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
        harness.engine.storedItems = [bank]

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(for: makeOneTimeCodeRequest(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        var moved = bank
        moved.login?.uris = [FfiVaultLoginUri(uri: "https://other-bank.example", matchType: nil)]
        harness.engine.storedItems = [moved]
        try await harness.store.sync()
        #expect(harness.store.items.first?.login?.uris.first?.uri == "https://other-bank.example")

        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.credentialIdentityNotFound.rawValue])

        controller.prepareOneTimeCodeCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "unrelated.example", type: .domain)]
        )
        await controller.prepareTask?.value
        await viewModel.select(moved, responder: responder)?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        let expected = try #require(try harness.store.totpCode(for: moved, timestampSecs: oneTimeCodeTimestamp))
        #expect(responder.completedOneTimeCodes == [expected.code])
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @available(macOS 15.0, *)
    func everyIdentityTheMapperRegistersForAnItemMatchesThatItem() throws {
        let items = [
            makeAutoFillLogin(
                id: "web",
                name: "Web",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [
                    ("https://Example.COM/login", nil),
                    ("example.org", 0),
                    ("https://trailing.example./path", nil),
                    ("https://sub.example.net/path", 1),
                    ("http://plain.example", 1),
                    ("https://starts.example/path", 2),
                    ("https://exact.example/a?b=1", 3),
                    ("https://Example.COM/other", nil),
                    ("androidapp://com.example.android", nil),
                    ("^https://regex.example", 4),
                    ("https://never.example", 5),
                    ("   ", nil),
                ]
            ),
            makeAutoFillLogin(
                id: "hosts",
                name: "Hosts",
                password: "HostPassword",
                uris: [
                    ("http://host.example:8080/path", nil),
                    ("192.168.1.10", nil),
                    ("https://[::1]:8443", nil),
                    ("2001:db8::1", nil),
                    ("wss://socket.example", nil),
                    ("iosapp://com.example.mobilebank", nil),
                ]
            ),
        ]
        let passwordIdentities = AutoFillCredentialMapper.credentialIdentities(from: items)
            .map { (service: $0.serviceIdentifier, recordIdentifier: $0.recordIdentifier) }
        let oneTimeCodeIdentities = AutoFillCredentialMapper.oneTimeCodeCredentialIdentities(from: items)
            .map { (service: $0.serviceIdentifier, recordIdentifier: $0.recordIdentifier) }
        let registered = passwordIdentities + oneTimeCodeIdentities

        #expect(passwordIdentities.count == 13)
        #expect(oneTimeCodeIdentities.count == 7)
        #expect(Set(registered.map(\.service.type)) == [.domain, .URL])
        for identity in registered {
            let item = try #require(items.first { $0.id == identity.recordIdentifier })
            let other = try #require(items.first { $0.id != identity.recordIdentifier })
            #expect(AutoFillCredentialMapper.serviceIdentifier(identity.service, matches: item))
            #expect(!AutoFillCredentialMapper.serviceIdentifier(identity.service, matches: other))
        }
    }

    @MainActor
    private func makeStoreWithTwoGitHubServices(
        harness: AutoFillTestHarness,
        reprompt: UInt8? = nil
    ) async throws -> VaultStore {
        harness.engine.storedItems = [
            makeAutoFillLogin(
                id: "gh-1",
                name: "GitHub",
                password: "GitHubPassword",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [("https://old.example", nil), ("https://new.example", nil)],
                reprompt: reprompt
            ),
        ]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        return try await harness.makeStoreOnSameStorage()
    }

    @MainActor
    private func removeOldService(in app: VaultStore) async throws {
        var edited = try #require(app.items.first { $0.id == "gh-1" })
        edited.login?.uris = [FfiVaultLoginUri(uri: "https://new.example", matchType: nil)]
        try await app.updateItem(edited)
    }

    private func passwordRequest(host: String) -> ASPasswordCredentialRequest {
        ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: host, type: .domain),
                user: "octocat",
                recordIdentifier: "gh-1"
            )
        )
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aRecordRequestForAServiceAnotherStoreRemovedIsNotFoundWithoutInteraction() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let app = try await makeStoreWithTwoGitHubServices(harness: harness)
        try await removeOldService(in: app)
        #expect(harness.store.items.first?.login?.uris.count == 2)

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.provideCredentialWithoutUserInteraction(for: passwordRequest(host: "old.example"))
        controller.provideCredentialWithoutUserInteraction(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "old.example")
        )

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == Array(
            repeating: ASExtensionError.credentialIdentityNotFound.rawValue,
            count: 2
        ))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(harness.store.frecency["gh-1"] == nil)

        controller.provideCredentialWithoutUserInteraction(for: passwordRequest(host: "new.example"))
        #expect(responder.completedCredentials.map(\.password) == ["GitHubPassword"])
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aRecordRequestForAServiceAnotherStoreRemovedIsNotFoundWhenThePromptOrUnlockedStoreAnswers() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let app = try await makeStoreWithTwoGitHubServices(harness: harness, reprompt: 1)

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.prepareInterfaceToProvideCredential(for: passwordRequest(host: "old.example"))
        await controller.prepareTask?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "GitHub")

        try await removeOldService(in: app)
        viewModel.masterPassword = "MasterPassword!2026"
        await viewModel.verifyMasterPassword(responder: responder)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.credentialIdentityNotFound.rawValue])

        controller.prepareInterfaceToProvideCredential(for: passwordRequest(host: "old.example"))
        await controller.prepareTask?.value
        controller.prepareInterfaceToProvideCredential(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "old.example")
        )
        await controller.prepareTask?.value

        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == Array(
            repeating: ASExtensionError.credentialIdentityNotFound.rawValue,
            count: 3
        ))
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    @MainActor
    func anIdentitySyncAfterAnotherStoreRemovedAServiceDoesNotRegisterIt() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let app = try await makeStoreWithTwoGitHubServices(harness: harness)
        try await removeOldService(in: app)
        let before = await harness.identityStore.replacedServices.count

        await harness.store.refreshCredentialIdentities()

        let replaced = await harness.identityStore.replacedServices
        #expect(replaced.count == before + 1)
        let registered = try #require(replaced.last)
        #expect(registered.contains { $0.contains("new.example") })
        #expect(!registered.contains { $0.contains("old.example") })
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func aRecordRequestIsNotFoundAndNoIdentitySyncRunsWhenTheItemCannotBeReRead() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        _ = try await makeStoreWithTwoGitHubServices(harness: harness)
        harness.engine.itemReadFailure = .Storage(message: "disk I/O error")
        let before = await harness.identityStore.replacedServices.count

        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)
        controller.provideCredentialWithoutUserInteraction(for: passwordRequest(host: "new.example"))
        controller.provideCredentialWithoutUserInteraction(
            for: makeOneTimeCodeRequest(recordIdentifier: "gh-1", host: "new.example")
        )
        await harness.store.refreshCredentialIdentities()

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == Array(
            repeating: ASExtensionError.credentialIdentityNotFound.rawValue,
            count: 2
        ))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(await harness.identityStore.replacedServices.count == before)
    }

    @Test(arguments: AutoFillRegistrationEnding.allCases)
    @MainActor
    func aRegistrationThatEndsWhileCreatingThePasskeyLeavesNoPasskeyInTheVault(_ ending: AutoFillRegistrationEnding) async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let run = try await unlockedRegistration(harness)
        defer { run.gate.open() }

        switch ending {
        case .userCancel:
            run.viewModel.cancel(responder: run.responder)
        case .newRequest:
            await run.viewModel.prepare(
                serviceIdentifiers: [ASCredentialServiceIdentifier(identifier: "other.example", type: .domain)],
                responder: run.responder
            )
        case .taskCancel:
            run.task.cancel()
        }
        run.gate.open()
        await run.task.value

        #expect(try orphanPasskeys(in: harness.engine).isEmpty)
        #expect(harness.engine.storedItems.isEmpty)
        #expect(run.responder.completedPasskeyRegistrations.isEmpty)
        let expectedCancels = ending == .userCancel ? [ASExtensionError.userCanceled.rawValue] : []
        #expect(run.responder.cancelledErrors.map(\.code) == expectedCancels)
        let lastIdentities = try #require(await harness.identityStore.replacedPasskeyCredentialIds.last)
        #expect(lastIdentities.isEmpty)
    }

    @Test
    @MainActor
    func aPasskeyStillBeingRegisteredIsNotOfferedByAnotherProcess() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let run = try await unlockedRegistration(harness)
        defer { run.gate.open() }

        let otherStore = try await harness.makeStoreOnSameStorage(sharingDefaults: true)
        #expect(otherStore.status == .unlocked)
        #expect(try orphanPasskeys(in: harness.engine).count == 1)
        let otherResponder = MockExtensionResponder()
        let otherViewModel = AutoFillViewModel(store: otherStore)
        await otherViewModel.prepare(
            serviceIdentifiers: [orphanService],
            passkeyParameters: orphanAssertionParameters(),
            responder: otherResponder
        )
        #expect(otherViewModel.matchingPasskeys.isEmpty)

        run.gate.open()
        await run.task.value
        #expect(run.responder.completedPasskeyRegistrations.count == 1)
        await otherViewModel.prepare(
            serviceIdentifiers: [orphanService],
            passkeyParameters: orphanAssertionParameters(),
            responder: otherResponder
        )
        try otherStore.reloadItemsFromSharedStorage()
        #expect(otherViewModel.matchingPasskeys.count == 1)
    }

    @Test
    @MainActor
    func cancellingAPasskeyAttachedToAnExistingLoginKeepsTheLoginWithoutThePasskey() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let existing = makeAutoFillLogin(
            id: "orphan-login",
            name: "Orphan Example",
            username: "alice",
            password: "Password!1",
            uris: [("https://orphan.example", nil)]
        )
        let run = try await unlockedRegistration(harness, existingItem: existing)
        defer { run.gate.open() }

        run.viewModel.cancel(responder: run.responder)
        run.gate.open()
        await run.task.value

        #expect(try orphanPasskeys(in: harness.engine).isEmpty)
        let kept = try #require(harness.engine.storedItems.first { $0.id == "orphan-login" })
        #expect(kept.login?.password == "Password!1")
        #expect(kept.login?.fido2Credentials.isEmpty == true)
        #expect(run.responder.completedPasskeyRegistrations.isEmpty)
    }

    @Test
    @MainActor
    func aVaultLockWhileCreatingThePasskeyNeverCompletesOrOffersIt() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let run = try await unlockedRegistration(harness)
        defer { run.gate.open() }

        try await harness.store.lock()
        run.gate.open()
        await run.task.value

        #expect(run.responder.completedPasskeyRegistrations.isEmpty)
        #expect(run.viewModel.errorMessage != nil)
        let orphan = try #require(try orphanPasskeys(in: harness.engine).first)

        try await harness.store.unlockWithBiometrics()
        let identitiesAfterUnlock = try #require(await harness.identityStore.replacedPasskeyCredentialIds.last)
        #expect(!identitiesAfterUnlock.contains(orphan.credentialIdRaw))
        await run.viewModel.prepare(
            serviceIdentifiers: [orphanService],
            passkeyParameters: orphanAssertionParameters(),
            responder: run.responder
        )
        #expect(run.viewModel.matchingPasskeys.isEmpty)

        try await harness.store.sync()
        #expect(try orphanPasskeys(in: harness.engine).isEmpty)
        #expect(run.responder.completedPasskeyRegistrations.isEmpty)
    }

    @Test
    @MainActor
    func aFailedCleanupIsReportedAndTheOrphanIsNotOfferedUntilItIsGone() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let run = try await unlockedRegistration(harness)
        defer { run.gate.open() }
        harness.engine.deleteFailure = .Network(message: "offline")

        run.viewModel.cancel(responder: run.responder)
        run.gate.open()
        await run.task.value

        #expect(run.responder.completedPasskeyRegistrations.isEmpty)
        #expect(run.viewModel.errorMessage?.contains("offline") == true)
        let orphan = try #require(try orphanPasskeys(in: harness.engine).first)
        let identitiesAfterCancel = try #require(await harness.identityStore.replacedPasskeyCredentialIds.last)
        #expect(!identitiesAfterCancel.contains(orphan.credentialIdRaw))

        await run.viewModel.prepare(
            serviceIdentifiers: [orphanService],
            passkeyParameters: orphanAssertionParameters(),
            responder: run.responder
        )
        #expect(run.viewModel.matchingPasskeys.isEmpty)

        let staleIdentityRequest = ASPasskeyCredentialRequest(
            credentialIdentity: ASPasskeyCredentialIdentity(
                relyingPartyIdentifier: orphanRpId,
                userName: "alice",
                credentialID: orphan.credentialIdRaw,
                userHandle: orphanUserHandle,
                recordIdentifier: AutoFillCredentialMapper.passkeyRecordIdentifier(
                    itemId: orphan.itemId,
                    credentialIdRaw: orphan.credentialIdRaw
                )
            ),
            clientDataHash: orphanClientDataHash,
            userVerificationPreference: .discouraged,
            supportedAlgorithms: [.ES256]
        )
        await run.viewModel.prepare(
            serviceIdentifiers: [orphanService],
            passkeyAssertionRequest: staleIdentityRequest,
            responder: run.responder
        )
        #expect(run.responder.completedPasskeyAssertions.isEmpty)
        #expect(run.responder.cancelledErrors.last?.code == ASExtensionError.credentialIdentityNotFound.rawValue)

        try await harness.store.sync()
        #expect(try orphanPasskeys(in: harness.engine).count == 1)
        await run.viewModel.prepare(
            serviceIdentifiers: [orphanService],
            passkeyParameters: orphanAssertionParameters(),
            responder: run.responder
        )
        #expect(run.viewModel.matchingPasskeys.isEmpty)

        harness.engine.deleteFailure = nil
        try await harness.store.sync()
        #expect(try orphanPasskeys(in: harness.engine).isEmpty)
        #expect(run.responder.completedPasskeyRegistrations.isEmpty)
    }

    @Test
    @MainActor
    func settlementDeletesAnOrphanThatTheInMemorySnapshotPredates() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let run = try await unlockedRegistration(harness)
        defer { run.gate.open() }
        harness.engine.deleteFailure = .Network(message: "offline")
        run.viewModel.cancel(responder: run.responder)
        run.gate.open()
        await run.task.value
        let orphanItems = harness.engine.storedItems
        #expect(try orphanPasskeys(in: harness.engine).count == 1)
        let pendingKeys = {
            harness.userDefaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("realcoffee.pendingPasskeyRegistration.") }
        }
        #expect(pendingKeys().count == 1)

        harness.engine.deleteFailure = nil
        harness.engine.storedItems = []
        let snapshotGate = AutoFillCallGate()
        defer { snapshotGate.open() }
        harness.engine.profileGate = snapshotGate
        let sync = Task { @MainActor in try await harness.store.sync() }
        try await snapshotGate.waitUntilEntered()
        harness.engine.storedItems = orphanItems
        snapshotGate.open()
        try await sync.value

        #expect(try orphanPasskeys(in: harness.engine).isEmpty)
        #expect(pendingKeys().isEmpty)
    }

    private static let repromptBiometricsReason = "Verify it is you to use this item"

    private static func repromptBank() -> FfiVaultItem {
        makeAutoFillLogin(
            id: "bank-1",
            name: "Bank",
            username: "alice",
            password: "BankPassword",
            totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
            uris: [("https://bank.example", nil)],
            reprompt: 1
        )
    }

    private static let bankServices = [ASCredentialServiceIdentifier(identifier: "bank.example", type: .domain)]

    @MainActor
    private static func promptedRepromptLogin(
        _ harness: AutoFillTestHarness
    ) async throws -> (viewModel: AutoFillViewModel, responder: MockExtensionResponder) {
        let bank = repromptBank()
        harness.engine.storedItems = [bank]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        await viewModel.prepare(serviceIdentifiers: bankServices, responder: responder)
        await viewModel.select(bank, responder: responder)?.value
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(harness.store.canVerifyWithBiometrics)
        return (viewModel, responder)
    }

    @Test
    @MainActor
    func touchIDAfterATouchIDUnlockCompletesARepromptPasswordRequestOnlyForThatRequest() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.repromptBank()]
        let request = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: Self.bankServices[0],
                user: "alice",
                recordIdentifier: "bank-1"
            )
        )
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(harness.biometrics.callCount == 1)
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(responder.completedCredentials.map(\.password) == ["BankPassword"])
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(viewModel.errorMessage == nil)
        #expect(!viewModel.isLoading)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)

        controller.prepareInterfaceToProvideCredential(for: request)
        await controller.prepareTask?.value
        #expect(responder.completedCredentials.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
    }

    @Test
    @MainActor
    @available(macOS 15.0, *)
    func touchIDCompletesARepromptOneTimeCodeRequest() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let bank = Self.repromptBank()
        harness.engine.storedItems = [bank]
        let responder = MockExtensionResponder()
        let viewModel = makeFixedClockViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: makeOneTimeCodeRequest(recordIdentifier: "bank-1"))
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedOneTimeCodes.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        let expected = try #require(try harness.store.totpCode(for: bank, timestampSecs: oneTimeCodeTimestamp))
        #expect(responder.completedOneTimeCodes == [expected.code])
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
    }

    @Test(arguments: [BiometricAuthError.cancelled, BiometricAuthError.userFallback])
    @MainActor
    func anAbandonedTouchIDPromptKeepsTheRepromptPromptWithoutAnError(_ error: BiometricAuthError) async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let (viewModel, responder) = try await Self.promptedRepromptLogin(harness)
        viewModel.masterPassword = "typed-so-far"
        harness.keychainBackend.authenticationGate = { throw error }

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(viewModel.errorMessage == nil)
        #expect(!viewModel.isLoading)
        #expect(viewModel.masterPassword == "typed-so-far")
    }

    @Test
    @MainActor
    func aStoredKeyThatDoesNotMatchCompletesNothingAndShowsAnError() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let (viewModel, responder) = try await Self.promptedRepromptLogin(harness)
        try harness.keychain.saveUserKey(Data(repeating: 0x55, count: 64))

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(viewModel.errorMessage == "The stored biometric key does not match the unlocked vault.")
        #expect(!viewModel.isLoading)
        #expect(harness.store.status == .unlocked)
    }

    @Test
    @MainActor
    func touchIDConfirmsARepromptPasskeyAssertionWithoutAMasterPassword() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "bank.example", itemId: "bank-1", itemName: "Bank", reprompt: 1)
        harness.engine.storedItems = [fixture.item]
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        let controller = CredentialProviderViewController(viewModel: viewModel, responder: responder)

        controller.prepareInterfaceToProvideCredential(for: fixture.request(.required))
        await controller.prepareTask?.value
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedPasskeyAssertions.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 1)
        let assertion = try #require(responder.completedPasskeyAssertions.first)
        try fixture.verifySignature(of: assertion)
        #expect(userVerifiedFlag(assertion.authenticatorData))
        #expect(harness.engine.lastAssertPasskeyRequest?.userVerified == true)
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(harness.biometrics.authenticateCallCount == 0)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
        #expect(viewModel.masterPasswordPrompt == nil)
        #expect(!viewModel.isPasskeyAssertionPromptMode)
    }

    @Test
    @MainActor
    func cancellingTheRequestWhileTheTouchIDReadIsHeldCompletesNothing() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let (viewModel, responder) = try await Self.promptedRepromptLogin(harness)

        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.keychainBackend.authenticationGate = { gate.pass() }
        let verifying = Task { await viewModel.verifyRepromptWithBiometrics(responder: responder) }
        try await gate.waitUntilEntered()
        viewModel.cancel(responder: responder)
        gate.open()
        await verifying.value

        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(harness.store.frecency["bank-1"] == nil)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
        #expect(viewModel.masterPasswordPrompt == nil)

        await viewModel.prepare(serviceIdentifiers: Self.bankServices, responder: responder)
        await viewModel.select(Self.repromptBank(), responder: responder)?.value
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
    }

    @Test
    @MainActor
    func lockingWhileTheTouchIDReadIsHeldCompletesNothing() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let (viewModel, responder) = try await Self.promptedRepromptLogin(harness)

        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.keychainBackend.authenticationGate = { gate.pass() }
        let verifying = Task { await viewModel.verifyRepromptWithBiometrics(responder: responder) }
        try await gate.waitUntilEntered()
        try await harness.store.lock()
        gate.open()
        await verifying.value

        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(harness.store.status == .locked)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(!viewModel.isLoading)

        await viewModel.unlockWithBiometrics(responder: responder)
        #expect(harness.store.status == .unlocked)
        #expect(responder.completedCredentials.isEmpty)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
    }

    @Test
    @MainActor
    func withBiometricUnlockOffTouchIDCompletesNothingAndReadsNoKey() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let (viewModel, responder) = try await Self.promptedRepromptLogin(harness)
        harness.store.isBiometricUnlockEnabled = false
        #expect(!harness.store.canVerifyWithBiometrics)
        let readsBefore = harness.biometrics.callCount

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)
        #expect(harness.biometrics.callCount == readsBefore)
        #expect(responder.completedCredentials.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(!viewModel.isLoading)
    }

    @Test
    @MainActor
    func aPlainBiometricUserVerificationInTheSameRequestDoesNotSatisfyAReprompt() async throws {
        let harness = try AutoFillTestHarness.make(prepopulateSignedInLocked: true)
        defer { harness.cleanup() }
        let plain = try makeAutoFillPasskeyFixture(rpId: "bank.example", itemId: "plain-1", itemName: "Plain")
        let bank = try makeAutoFillPasskeyFixture(rpId: "bank.example", itemId: "bank-1", itemName: "Bank", reprompt: 1)
        harness.engine.storedItems = [plain.item, bank.item]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()

        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store)
        await viewModel.prepare(
            serviceIdentifiers: [bank.serviceIdentifier],
            passkeyParameters: AutoFillPasskeyRequestParameters(
                relyingPartyIdentifier: "bank.example",
                clientDataHash: bank.clientDataHash,
                userVerificationPreference: .required,
                allowedCredentials: []
            ),
            responder: responder
        )
        let plainEntry = try #require(viewModel.matchingPasskeys.first { $0.itemId == "plain-1" })
        let bankEntry = try #require(viewModel.matchingPasskeys.first { $0.itemId == "bank-1" })

        await viewModel.selectPasskey(plainEntry, responder: responder)
        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(responder.completedPasskeyAssertions.count == 1)

        await viewModel.selectPasskey(bankEntry, responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 1)
        #expect(viewModel.masterPasswordPrompt?.itemName == "Bank")
        #expect(harness.biometrics.authenticateCallCount == 1)

        await viewModel.verifyRepromptWithBiometrics(responder: responder)
        #expect(responder.completedPasskeyAssertions.count == 2)
        let assertion = try #require(responder.completedPasskeyAssertions.last)
        try bank.verifySignature(of: assertion)
        #expect(harness.engine.lastAssertPasskeyRequest?.itemId == "bank-1")
        #expect(harness.keychainBackend.biometryOnlyReadReasons == [Self.repromptBiometricsReason])
        #expect(harness.biometrics.authenticateCallCount == 1)
        #expect(viewModel.masterPasswordPrompt == nil)
    }
}

final class AutoFillManualSleep: @unchecked Sendable {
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
struct AutoFillRefreshBeforeFillTests {
    private static let services = [ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)]

    private static func github(password: String = "LocalPassword", reprompt: UInt8? = nil) -> FfiVaultItem {
        makeAutoFillLogin(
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
    private static func waitUntilRefreshEnds(_ harness: AutoFillTestHarness) async throws {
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
        responder: MockExtensionResponder
    ) -> Task<Void, Never> {
        Task { @MainActor in
            await viewModel.prepare(serviceIdentifiers: services, requestedRecordId: "gh-1", responder: responder)
        }
    }

    @Test
    @MainActor
    func anUnchangedVaultFillsAtTheEndOfTheUnlockWithoutWaiting() async throws {
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshFailure = .Network(message: "offline")
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword", reprompt: 1)]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let first = MockExtensionResponder()
        let second = MockExtensionResponder()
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
    func aRefreshThatLandsAfterTheRequestWasCancelledCompletesNothing() async throws {
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: responder)
        try await sleep.waitUntilSleeping()
        viewModel.cancel(responder: responder)
        gate.open()
        await fill.value
        try await Self.waitUntilRefreshEnds(harness)

        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.map(\.code) == [ASExtensionError.userCanceled.rawValue])
        #expect(sleep.elapsedCount == 0)
    }

    private static func work(password: String = "WorkPassword") -> FfiVaultItem {
        makeAutoFillLogin(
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.work()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword"), Self.work(password: "WorkServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github(), Self.work()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword"), Self.work(password: "WorkServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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

    @Test(.serialized, arguments: AutoFillRefreshWaitKind.allCases, AutoFillRefreshWaitEnding.allCases)
    @MainActor
    func cancelDuringAWaitLeavesNothingThatCompletesLater(
        wait: AutoFillRefreshWaitKind,
        ending: AutoFillRefreshWaitEnding
    ) async throws {
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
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

    @Test
    @MainActor
    func anAutomaticWaitWhoseTaskIsCancelledLeavesNothingLoading() async throws {
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [Self.github()]
        harness.engine.refreshedItems = [Self.github(password: "ServerPassword")]
        let gate = AutoFillCallGate()
        defer { gate.open() }
        harness.engine.refreshGate = gate
        let sleep = AutoFillManualSleep()
        let responder = MockExtensionResponder()
        let viewModel = AutoFillViewModel(store: harness.store, clock: sleep.clock)

        let fill = Self.requestFill(viewModel, responder: responder)
        try await sleep.waitUntilSleeping()
        #expect(viewModel.isLoading)
        fill.cancel()
        await fill.value

        #expect(!viewModel.isLoading)
        gate.open()
        try await Self.waitUntilRefreshEnds(harness)
        await Task.yield()
        #expect(responder.completedCredentials.isEmpty)
        #expect(responder.cancelledErrors.isEmpty)
    }

    @MainActor
    private static func unlockedViewModelWithGatedVerification(
        _ harness: AutoFillTestHarness,
        items: [FfiVaultItem],
        refreshRunning: Bool
    ) async throws -> (viewModel: AutoFillViewModel, sleep: AutoFillManualSleep, refreshGate: AutoFillCallGate, verificationGate: AutoFillCallGate) {
        harness.engine.storedItems = items
        try await harness.store.bootstrap()
        try await harness.store.unlockWithBiometrics()
        let refreshGate = AutoFillCallGate()
        if refreshRunning {
            harness.engine.refreshGate = refreshGate
        }
        let verificationGate = AutoFillCallGate()
        harness.biometrics.authenticateGate = verificationGate
        let sleep = AutoFillManualSleep()
        return (AutoFillViewModel(store: harness.store, clock: sleep.clock), sleep, refreshGate, verificationGate)
    }

    @MainActor
    private static func settleRefresh(
        _ harness: AutoFillTestHarness,
        refreshGate: AutoFillCallGate,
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
        responder: MockExtensionResponder,
        harness: AutoFillTestHarness,
        refreshGate: AutoFillCallGate,
        sleep: AutoFillManualSleep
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        let fixture = try makeAutoFillPasskeyFixture(rpId: "github.com", itemId: "gh-1", itemName: "GitHub")
        let setup = try await Self.unlockedViewModelWithGatedVerification(
            harness,
            items: [fixture.item],
            refreshRunning: refreshRunning
        )
        defer { setup.refreshGate.open() }
        defer { setup.verificationGate.open() }
        let responder = MockExtensionResponder()
        let viewModel = setup.viewModel
        await viewModel.prepare(
            serviceIdentifiers: [fixture.serviceIdentifier],
            passkeyParameters: AutoFillPasskeyRequestParameters(
                relyingPartyIdentifier: fixture.rpId,
                clientDataHash: fixture.clientDataHash,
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
        let harness = try AutoFillTestHarness.make()
        defer { harness.cleanup() }
        let setup = try await Self.unlockedViewModelWithGatedVerification(
            harness,
            items: [Self.github()],
            refreshRunning: refreshRunning
        )
        defer { setup.refreshGate.open() }
        defer { setup.verificationGate.open() }
        let responder = MockExtensionResponder()
        let viewModel = setup.viewModel
        await viewModel.prepare(
            serviceIdentifiers: [orphanService],
            passkeyRegistrationRequest: ASPasskeyCredentialRequest(
                credentialIdentity: ASPasskeyCredentialIdentity(
                    relyingPartyIdentifier: orphanRpId,
                    userName: "alice",
                    credentialID: Data(),
                    userHandle: orphanUserHandle,
                    recordIdentifier: nil
                ),
                clientDataHash: orphanClientDataHash,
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

enum AutoFillRefreshWaitKind: CaseIterable, Sendable {
    case automatic
    case pick
}

enum AutoFillRefreshWaitEnding: CaseIterable, Sendable {
    case refreshLands
    case capExpires
}
