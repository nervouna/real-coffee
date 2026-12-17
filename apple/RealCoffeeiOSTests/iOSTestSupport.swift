import AuthenticationServices
import Foundation
import Security
import RealCoffeeKit
import UIKit

final class iOSTestCredentialIdentityStoreClient: CredentialIdentityStoreClient, @unchecked Sendable {
    func state() async -> CredentialIdentityStoreState {
        CredentialIdentityStoreState(isEnabled: false, supportsIncrementalUpdates: false)
    }

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {}

    func removeAllCredentialIdentities() async throws {}
}

final class iOSTestKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KeychainLookupQuery: KeychainWriteRequest] = [:]

    func save(_ request: KeychainWriteRequest) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = KeychainLookupQuery(
            service: request.service,
            account: request.account,
            accessGroup: request.accessGroup
        )
        storage[key] = request
    }

    func load(_ query: KeychainLookupQuery) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[query]?.data
    }

    func delete(_ query: KeychainLookupQuery) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: query)
    }

    var itemCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    var authenticationGate: (@Sendable () throws -> Void)?

    private var authenticatedReads: [String] = []
    private var biometryOnlyReads: [String] = []

    var authenticatedReadReasons: [String] {
        lock.withLock { authenticatedReads }
    }

    var biometryOnlyReadReasons: [String] {
        lock.withLock { biometryOnlyReads }
    }

    func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        lock.withLock { authenticatedReads.append(reason) }
        try authenticationGate?()
        return try load(query)
    }

    func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        lock.withLock { biometryOnlyReads.append(reason) }
        try authenticationGate?()
        return try load(query)
    }
}

final class iOSTestBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    private(set) var callCount = 0

    init(
        available: Bool = true,
        nextResult: Result<Void, BiometricAuthError> = .success(())
    ) {
        self.available = available
        self.nextResult = nextResult
    }

    func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return available
    }

    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {
        let result = lock.withLock {
            return nextResult
        }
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

    func attach(to backend: iOSTestKeychainBackend) {
        backend.authenticationGate = { [self] in try gateKeychainRead() }
    }
}

final class iOSTestVaultEngine: FfiVaultEngineProtocol, @unchecked Sendable {
    private let lockState = NSLock()

    var currentStatus: FfiVaultStatus = .signedOut
    var storedProfile: FfiVaultProfile?
    var storedLastSyncAtMs: Int64?
    var storedItems: [FfiVaultItem] = []
    var storedSshPrivateKeys: [String: String] = [:]
    var storedFolders: [FfiVaultFolder] = []
    var storedUserKey = Data(repeating: 0x3b, count: 64)
    var storedSessionTokens: FfiSessionTokens?
    var expectedMasterPassword = "MasterPassword!2026"
    var requireTwoFactorOnFirstSignIn = false
    var nextItemNumber = 100
    var nextFolderNumber = 100

    private(set) var lastRememberFlag: Bool?
    private(set) var lastTwoFactorCode: String?
    private(set) var lockCallCount = 0
    private(set) var syncCallCount = 0
    private(set) var unlockWithUserKeyCallCount = 0
    private(set) var verifyMasterPasswordCallCount = 0

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lockState.lock()
        defer { lockState.unlock() }
        return try body()
    }

    func sessionEpoch() throws -> UInt64 { 0 }

    func status() -> FfiVaultStatus {
        withLock { currentStatus }
    }

    func signIn(
        email: String,
        masterPassword: String,
        twoFactorCodeOpt: String?,
        twoFactorProviderOpt: FfiTwoFactorProvider?,
        remember: Bool
    ) throws -> FfiSignInOutcome {
        try withLock {
            if email.isEmpty || masterPassword.isEmpty {
                throw FfiError.InvalidInput(message: "missing credentials")
            }
            lastRememberFlag = remember
            lastTwoFactorCode = twoFactorCodeOpt
            if requireTwoFactorOnFirstSignIn && twoFactorCodeOpt == nil {
                return .twoFactorRequired(
                    challenge: FfiTwoFactorChallenge(
                        providers: [.authenticator, .email],
                        providerDataJson: "{}",
                        error: "invalid_grant",
                        errorDescription: "Two factor required."
                    )
                )
            }
            if let code = twoFactorCodeOpt, code != "123456" {
                throw FfiError.Auth(message: "invalid 2FA code")
            }
            currentStatus = .unlocked
            expectedMasterPassword = masterPassword
            storedProfile = FfiVaultProfile(
                id: "user-1",
                name: "Alice",
                email: email,
                emailVerified: true,
                premium: true,
                masterPasswordHint: nil,
                culture: "en-US",
                twoFactorEnabled: requireTwoFactorOnFirstSignIn,
                securityStamp: nil,
                kdf: .pbkdf2(iterations: 600_000)
            )
            storedSessionTokens = FfiSessionTokens(
                accessToken: "access-token-1",
                tokenType: "Bearer",
                refreshToken: "refresh-token-1",
                twoFactorToken: remember ? "remember-token-1" : nil
            )
            return .unlocked
        }
    }

    func unlockWithPassword(masterPassword: String) throws {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            guard masterPassword == expectedMasterPassword else {
                throw FfiError.Auth(message: "invalid master password")
            }
            currentStatus = .unlocked
        }
    }

    func verifyMasterPassword(masterPassword: String) throws {
        try withLock {
            verifyMasterPasswordCallCount += 1
            switch currentStatus {
            case .signedOut:
                throw FfiError.SignedOut
            case .locked:
                throw FfiError.VaultLocked
            case .unlocked:
                guard masterPassword == expectedMasterPassword else {
                    throw FfiError.Auth(message: "invalid master password")
                }
            }
        }
    }

    func unlockWithUserKey(bytes: Data) throws {
        try withLock {
            unlockWithUserKeyCallCount += 1
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            guard bytes == storedUserKey else {
                throw FfiError.Auth(message: "invalid user key")
            }
            currentStatus = .unlocked
        }
    }

    func exportUserKeyForKeystore() throws -> Data {
        try withLock {
            switch currentStatus {
            case .signedOut: throw FfiError.SignedOut
            case .locked: throw FfiError.VaultLocked
            case .unlocked: return storedUserKey
            }
        }
    }

    func attachSession(tokens: FfiSessionTokens) throws {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            storedSessionTokens = tokens
        }
    }

    func exportSessionForKeystore() throws -> FfiSessionTokens? {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            return storedSessionTokens
        }
    }

    func lock() throws {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            lockCallCount += 1
            currentStatus = .locked
        }
    }

    func signOut() throws {
        withLock {
            currentStatus = .signedOut
            storedProfile = nil
            storedLastSyncAtMs = nil
            storedItems = []
            storedFolders = []
            storedSessionTokens = nil
        }
    }

    func sync() throws -> FfiSyncSummary {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            syncCallCount += 1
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

    func syncIfChanged() throws -> FfiSyncIfChangedOutcome {
        .synced(summary: try sync())
    }

    func lastSyncAtMs() throws -> Int64? {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            return storedLastSyncAtMs
        }
    }

    func profile() throws -> FfiVaultProfile? {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            return storedProfile
        }
    }

    func listItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            return storedItems.filter { $0.deletedDate == nil }
        }
    }

    func listDeletedItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            return storedItems.filter { $0.deletedDate != nil }
        }
    }

    func listAllItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            return storedItems
        }
    }

    func getItem(id: String) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            guard let found = storedItems.first(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            return found
        }
    }

    func sshPrivateKey(id: String, expectedEpoch: UInt64?) throws -> String? {
        try withLock {
            try requireUnlocked()
            return storedSshPrivateKeys[id]
        }
    }

    func listFolders() throws -> [FfiVaultFolder] {
        try withLock {
            try requireUnlocked()
            return storedFolders
        }
    }

    func getFolder(id: String) throws -> FfiVaultFolder {
        try withLock {
            try requireUnlocked()
            guard let found = storedFolders.first(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing folder \(id)")
            }
            return found
        }
    }

    func createItem(item: NewFfiVaultItem, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            nextItemNumber += 1
            let created = FfiVaultItem(
                id: "item-\(nextItemNumber)",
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
            let derived = Self.derivingApiCredential(created)
            storedItems.append(derived)
            return derived
        }
    }

    private static func derivingApiCredential(_ item: FfiVaultItem) -> FfiVaultItem {
        var result = item
        result.isApiCredential = item.cipherType == .login && item.fields.contains {
            $0.name == "Real Coffee kind" && $0.fieldType == .text && $0.value == "api-credential"
        }
        let expires = item.fields.first {
            $0.fieldType == .text && $0.name?.caseInsensitiveCompare("Expires") == .orderedSame
        }?.value
        result.apiCredentialExpiry = result.isApiCredential ? expires : nil
        return result
    }

    func updateItem(item: FfiVaultItem, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == item.id }) else {
                throw FfiError.NotFound(message: "missing item \(item.id)")
            }
            let derived = Self.derivingApiCredential(item)
            storedItems[index] = derived
            return derived
        }
    }

    func softDeleteItem(id: String, expectedEpoch: UInt64?) throws {
        try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = "2026-12-05T01:00:00Z"
        }
    }

    func restoreItem(id: String, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = nil
            return storedItems[index]
        }
    }

    func deleteItem(id: String, expectedEpoch: UInt64?) throws {
        try withLock {
            try requireUnlocked()
            storedItems.removeAll { $0.id == id }
        }
    }

    func createFolder(name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder {
        try withLock {
            try requireUnlocked()
            nextFolderNumber += 1
            let folder = FfiVaultFolder(
                id: "folder-\(nextFolderNumber)",
                name: name,
                creationDate: "2026-12-05T00:00:00Z",
                revisionDate: "2026-12-05T00:00:00Z"
            )
            storedFolders.append(folder)
            return folder
        }
    }

    func createPasskey(request: FfiCreatePasskeyRequest, expectedEpoch: UInt64?) throws -> FfiCreatePasskeyOutcome {
        throw FfiError.InvalidInput(message: "passkey not implemented in mock")
    }

    func assertPasskey(request: FfiAssertPasskeyRequest, expectedEpoch: UInt64?) throws -> FfiAssertPasskeyOutcome {
        throw FfiError.InvalidInput(message: "passkey not implemented in mock")
    }

    func listPasskeysForRp(rpId: String, allowCredentialIds: [Data]) throws -> [FfiVaultPasskeyEntry] {
        try withLock {
            try requireUnlocked()
            return []
        }
    }

    private func requireUnlocked() throws {
        switch currentStatus {
        case .signedOut: throw FfiError.SignedOut
        case .locked: throw FfiError.VaultLocked
        case .unlocked: break
        }
    }
}

struct iOSTestStoreHarness {
    let store: VaultStore
    let engine: iOSTestVaultEngine
    let keychainBackend: iOSTestKeychainBackend
    let biometrics: iOSTestBiometricAuthenticator
    let pasteboard: UIPasteboard
    let userDefaults: UserDefaults
    let defaultsSuiteName: String
    let tempDir: URL

    @MainActor
    static func make(
        engine: iOSTestVaultEngine = iOSTestVaultEngine(),
        keychainBackend: iOSTestKeychainBackend = iOSTestKeychainBackend(),
        biometrics: iOSTestBiometricAuthenticator = iOSTestBiometricAuthenticator(),
        defaultsSuiteName: String? = nil
    ) -> iOSTestStoreHarness {
        let suiteName = defaultsSuiteName ?? "io.damao.realcoffee.iostest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-iostests-\(UUID().uuidString)", isDirectory: true)
        let pasteboard = UIPasteboard.withUniqueName()
        let storagePaths = StoragePaths(baseDirectory: tempDir, source: .custom)
        let environment = AppEnvironment(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            keychainService: "io.damao.realcoffee.iostest",
            keychainAccessGroup: nil,
            storagePaths: storagePaths
        )
        let keychain = KeychainStore(
            service: environment.keychainService,
            accessGroup: environment.keychainAccessGroup,
            backend: keychainBackend
        )
        let clipboard = ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 30)
        biometrics.attach(to: keychainBackend)
        let store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: clipboard,
            userDefaults: defaults,
            engine: engine,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(
                store: iOSTestCredentialIdentityStoreClient()
            )
        )
        return iOSTestStoreHarness(
            store: store,
            engine: engine,
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            userDefaults: defaults,
            defaultsSuiteName: suiteName,
            tempDir: tempDir
        )
    }

    @MainActor
    func cleanup() {
        UIPasteboard.remove(withName: pasteboard.name)
        userDefaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }
}

enum iOSTestFixtures {
    static func login(
        id: String,
        name: String,
        username: String? = "alice",
        password: String? = "Str0ng!Pass#99",
        totp: String? = nil,
        uri: String? = nil,
        passwordRevisionDate: String? = nil,
        folderId: String? = nil,
        favorite: Bool = false,
        deletedDate: String? = nil,
        fields: [FfiVaultField] = [],
        notes: String? = nil,
        isApiCredential: Bool = false,
        apiCredentialExpiry: String? = nil
    ) -> FfiVaultItem {
        let uris = uri.map { [FfiVaultLoginUri(uri: $0, matchType: nil)] } ?? []
        var item = FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: folderId,
            cipherType: .login,
            name: name,
            notes: notes,
            favorite: favorite,
            reprompt: nil,
            fields: fields,
            login: FfiVaultLogin(
                username: username,
                password: password,
                totp: totp,
                uris: uris,
                passwordRevisionDate: passwordRevisionDate,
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
            deletedDate: deletedDate
        )
        item.isApiCredential = isApiCredential
        item.apiCredentialExpiry = apiCredentialExpiry
        return item
    }

    static func secureNote(
        id: String,
        name: String,
        notes: String?,
        fields: [FfiVaultField] = [],
        folderId: String? = nil,
        favorite: Bool = false
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: folderId,
            cipherType: .secureNote,
            name: name,
            notes: notes,
            favorite: favorite,
            reprompt: nil,
            fields: fields,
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
    }

    static func card(
        id: String,
        name: String,
        brand: String = "Visa",
        last4: String = "4242",
        folderId: String? = nil,
        favorite: Bool = false
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: folderId,
            cipherType: .card,
            name: name,
            notes: nil,
            favorite: favorite,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: nil,
            card: FfiVaultCard(
                cardholderName: "Alice Example",
                brand: brand,
                number: "411111111111\(last4)",
                expMonth: "12",
                expYear: "2029",
                code: "123"
            ),
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    static func sshKey(
        id: String,
        name: String,
        publicKey: String? = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakePublicKey",
        fingerprint: String? = "SHA256:fakeFingerprint"
    ) -> FfiVaultItem {
        var item = login(id: id, name: name)
        item.cipherType = .sshKey
        item.login = nil
        item.sshKey = FfiVaultSshKey(publicKey: publicKey, keyFingerprint: fingerprint)
        return item
    }

    static func identity(
        id: String,
        name: String,
        firstName: String = "Alice",
        lastName: String = "Example"
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .identity,
            name: name,
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: nil,
            card: nil,
            identity: FfiVaultIdentity(
                title: "Ms",
                firstName: firstName,
                middleName: nil,
                lastName: lastName,
                address1: "1 Infinite Loop",
                address2: nil,
                address3: nil,
                city: "Cupertino",
                state: "CA",
                postalCode: "95014",
                country: "US",
                company: "Real Coffee",
                email: "alice@example.com",
                phone: "+1-555-0100",
                ssn: "123-45-6789",
                username: "alice",
                passportNumber: "P1234567",
                licenseNumber: "D9876543"
            ),
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }
}
