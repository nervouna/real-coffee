#if DEBUG
import AuthenticationServices
import Foundation
import RealCoffeeKit
import SwiftUI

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
        if let detail = detailFixture() {
            engine.storedItems = [detail]
            engine.storedFolders = [
                FfiVaultFolder(id: "personal", name: "Personal", creationDate: nil, revisionDate: nil)
            ]
        } else if CommandLine.arguments.contains("-rcWatchtower") {
            engine.storedItems = watchtowerItems()
        } else if CommandLine.arguments.contains("-rcEnvironmentNote"),
                  let ordinary = items().first(where: { $0.cipherType == .secureNote }),
                  let login = items().first(where: { $0.cipherType == .login }) {
            var environment = ordinary
            environment.id = "fixture-environment"
            environment.name = "Workspace"
            environment.notes = "# private-marker\nREGION=mountain-value\nEMPTY=\nREGION='delta-value'"
            environment.fields = [FfiVaultField(name: "Team", fieldType: .text, value: "Example", linkedId: nil)]
            environment.reprompt = CommandLine.arguments.contains("-rcEnvironmentReprompt") ? 1 : nil
            engine.storedItems = [environment, ordinary, login]
        } else {
            engine.storedItems = isLong ? items() + filler() : items()
        }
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

    private static func detailFixture() -> FfiVaultItem? {
        guard let variant = CommandLine.arguments.first(where: { $0.hasPrefix("-rcDetail-") }),
              var item = items().first(where: { $0.name == loginName })
        else {
            return nil
        }
        if variant.hasPrefix("-rcDetail-card-"), var card = items().first(where: { $0.name == cardName }) {
            switch variant {
            case "-rcDetail-card-unknown": card.card?.brand = "Local Visa Alternative"
            case "-rcDetail-card-gated": card.reprompt = 1
            case "-rcDetail-card-narrow": card.card?.brand = "UnionPay"
            default: return nil
            }
            return card
        }
        item.name = "Northwind"
        item.folderId = "personal"
        item.creationDate = "2026-12-08T09:42:00.000Z"
        item.revisionDate = item.creationDate
        item.login?.username = "avery.chen"
        item.login?.password = "vK9#mQ2$xL7!pR4&wZ8^nB3*"
        item.login?.uris = []
        let website = FfiVaultLoginUri(uri: "https://northwind.example", matchType: nil)
        switch variant {
        case "-rcDetail-populated", "-rcDetail-gated":
            item.login?.totp = "GEZDGNBVGY3TQOJQ"
            item.login?.uris = [website]
            item.revisionDate = "2026-12-18T14:23:00.000Z"
            if variant == "-rcDetail-gated" {
                item.reprompt = 1
            }
        case "-rcDetail-minimal":
            break
        case "-rcDetail-long":
            item.name = "Northwind design and engineering shared services in Singapore"
            item.folderId = nil
            item.login?.username = nil
            item.login?.password = nil
            item.login?.totp = " "
            item.login?.uris = [
                FfiVaultLoginUri(uri: nil, matchType: nil),
                website,
                FfiVaultLoginUri(uri: "", matchType: nil),
                FfiVaultLoginUri(uri: otherAddress, matchType: nil),
            ]
            item.notes = Array(repeating: "Synthetic note", count: 64).joined(separator: "\n")
        default:
            return nil
        }
        return item
    }

    static func watchtowerItems() -> [FfiVaultItem] {
        guard let login = items().first(where: { $0.cipherType == .login }) else { return [] }
        let shared = "UniqueEnough!Reused#9482"
        let examples: [(String, String?)] = [
            ("Ash", "password"), ("Birch", "letmein"), ("Cedar", shared),
            ("Elm", shared), ("Pine", shared), ("Willow", nil),
        ]
        return examples.map { name, sample in
            var item = login
            item.id = "fixture-\(name)"
            item.name = name
            item.revisionDate = name == "Ash" ? "2020-01-01T00:00:00Z" : nil
            item.reprompt = name == "Birch" ? 1 : nil
            item.login?.username = nil
            item.login?.password = sample
            item.login?.totp = ["Pine", "Willow"].contains(name) ? "JBSWY3DPEHPK3PXP" : nil
            item.login?.uris = name == "Willow" ? [] : [
                FfiVaultLoginUri(uri: "http://example.invalid", matchType: nil)
            ]
            return item
        }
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

struct iOSCardFixtureLayout: ViewModifier {
    func body(content: Content) -> some View {
        if iOSUITestFixture.isActive && CommandLine.arguments.contains("-rcDetail-card-narrow") {
            content
                .frame(width: 320)
                .dynamicTypeSize(.accessibility2)
                .environment(\.colorScheme, .dark)
        } else {
            content
        }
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
