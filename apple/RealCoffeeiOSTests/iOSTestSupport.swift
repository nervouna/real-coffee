import AuthenticationServices
import Foundation
import Security
import RealCoffeeKit
import UIKit
@testable import RealCoffeeiOS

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
        defaultsSuiteName: String? = nil,
        identityStore: any CredentialIdentityStoreClient = iOSTestCredentialIdentityStoreClient()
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
            credentialIdentitySyncService: CredentialIdentitySyncService(store: identityStore)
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
