#if DEBUG
import AuthenticationServices
import Foundation
import RealCoffeeKit

enum iOSUITestFixture {
    static let launchArgument = "-rcUITestFixture"
    static let longLaunchArgument = "-rcUITestLongFixture"
    static let loginName = "Fixture Login"
    static let cardName = "Fixture Card"
    static let numberlessCardName = "Fixture Numberless Card"
    static let noteName = "Fixture Note"
    static let username = "alice@example.com"
    static let password = "Str0ng!Pass#99"
    static let webAddress = "https://example.com/login"
    static let otherAddress = "ssh://build.example.com"

    static var isActive: Bool {
        CommandLine.arguments.contains(launchArgument) || isLong
    }

    static var isLong: Bool {
        CommandLine.arguments.contains(longLaunchArgument)
    }

    static func filler() -> [FfiVaultItem] {
        let trashedNoteIndex = 16
        return (1...trashedNoteIndex).map { index in
            FfiVaultItem(
                id: "fixture-filler-\(index)",
                organizationId: nil,
                folderId: nil,
                cipherType: .secureNote,
                name: "Filler Note \(index)",
                notes: "Filler",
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
                deletedDate: index == trashedNoteIndex ? "2026-12-05T01:00:00Z" : nil
            )
        }
    }

    @MainActor
    static func makeStore() -> (store: VaultStore, userDefaults: UserDefaults) {
        let engine = iOSTestVaultEngine()
        engine.storedItems = isLong ? items() + filler() : items()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-uitest-\(UUID().uuidString)", isDirectory: true)
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.uitest",
            storagePaths: StoragePaths(baseDirectory: tempRoot, source: .custom)
        )
        let defaults = UserDefaults(suiteName: "io.damao.realcoffee.uitest") ?? .standard
        let store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(
                service: environment.keychainService,
                accessGroup: nil,
                backend: FixtureKeychainBackend()
            ),
            biometricAuthenticator: FixtureBiometricAuthenticator(),
            userDefaults: defaults,
            engine: engine,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: FixtureCredentialIdentityStore())
        )
        return (store, defaults)
    }

    @MainActor
    static func signIn(_ store: VaultStore) async {
        _ = try? await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
    }

    static func items() -> [FfiVaultItem] {
        [
            FfiVaultItem(
                id: "fixture-login",
                organizationId: nil,
                folderId: nil,
                cipherType: .login,
                name: loginName,
                notes: nil,
                favorite: false,
                reprompt: nil,
                fields: [],
                login: FfiVaultLogin(
                    username: username,
                    password: password,
                    totp: nil,
                    uris: [
                        FfiVaultLoginUri(uri: webAddress, matchType: nil),
                        FfiVaultLoginUri(uri: otherAddress, matchType: nil),
                    ],
                    passwordRevisionDate: nil,
                    fido2Credentials: []
                ),
                secureNote: nil,
                card: nil,
                identity: nil,
                sshKey: nil,
                passwordHistory: [],
                collectionIds: [],
                revisionDate: "2026-12-10T09:30:00.000Z",
                creationDate: "2026-11-02T14:05:00.000Z",
                deletedDate: nil
            ),
            FfiVaultItem(
                id: "fixture-card",
                organizationId: nil,
                folderId: nil,
                cipherType: .card,
                name: cardName,
                notes: nil,
                favorite: false,
                reprompt: nil,
                fields: [],
                login: nil,
                secureNote: nil,
                card: FfiVaultCard(
                    cardholderName: "Alice Example",
                    brand: "Visa",
                    number: "4111111111114242",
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
            ),
            FfiVaultItem(
                id: "fixture-numberless-card",
                organizationId: nil,
                folderId: nil,
                cipherType: .card,
                name: numberlessCardName,
                notes: nil,
                favorite: false,
                reprompt: nil,
                fields: [],
                login: nil,
                secureNote: nil,
                card: FfiVaultCard(
                    cardholderName: "Bob Example",
                    brand: "Mastercard",
                    number: nil,
                    expMonth: "06",
                    expYear: "2030",
                    code: nil
                ),
                identity: nil,
                sshKey: nil,
                passwordHistory: [],
                collectionIds: [],
                revisionDate: nil,
                creationDate: nil,
                deletedDate: nil
            ),
            FfiVaultItem(
                id: "fixture-note",
                organizationId: nil,
                folderId: nil,
                cipherType: .secureNote,
                name: noteName,
                notes: CommandLine.arguments.contains("-rcUITestEmptyNote") ? nil : "Door code 4821",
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
            ),
        ]
    }
}

private final class FixtureKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KeychainLookupQuery: KeychainWriteRequest] = [:]

    func save(_ request: KeychainWriteRequest) throws {
        lock.withLock {
            storage[KeychainLookupQuery(
                service: request.service,
                account: request.account,
                accessGroup: request.accessGroup
            )] = request
        }
    }

    func load(_ query: KeychainLookupQuery) throws -> Data? {
        lock.withLock { storage[query]?.data }
    }

    func delete(_ query: KeychainLookupQuery) throws {
        _ = lock.withLock { storage.removeValue(forKey: query) }
    }

    func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        try load(query)
    }

    func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        try load(query)
    }
}

private struct FixtureBiometricAuthenticator: BiometricAuthenticator {
    func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool {
        false
    }

    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {}
}

private struct FixtureCredentialIdentityStore: CredentialIdentityStoreClient {
    func state() async -> CredentialIdentityStoreState {
        CredentialIdentityStoreState(isEnabled: false, supportsIncrementalUpdates: false)
    }

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {}

    func removeAllCredentialIdentities() async throws {}
}
#endif
