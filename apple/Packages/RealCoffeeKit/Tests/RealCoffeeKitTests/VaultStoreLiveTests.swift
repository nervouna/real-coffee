import Foundation
import Testing
@testable import RealCoffeeKit

private struct LiveVaultConfiguration {
    let baseUrl: String
    let email: String
    let password: String

    static func fromEnvironment() -> LiveVaultConfiguration? {
        let environment = ProcessInfo.processInfo.environment
        guard let baseUrl = environment["RC_VW_URL"], !baseUrl.isEmpty,
              let email = environment["RC_APPLE_E2E_EMAIL"], !email.isEmpty,
              let password = environment["RC_APPLE_E2E_PASSWORD"], !password.isEmpty
        else {
            return nil
        }
        return LiveVaultConfiguration(baseUrl: baseUrl, email: email, password: password)
    }
}

@MainActor
private func makeLiveStore(
    scratch: URL,
    backend: MockKeychainBackend = MockKeychainBackend()
) -> VaultStore {
    let environment = AppEnvironment(
        appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
        keychainService: "io.damao.realcoffee.live-test",
        keychainAccessGroup: nil,
        storagePaths: StoragePaths(baseDirectory: scratch, source: .custom)
    )
    let keychain = KeychainStore(
        service: environment.keychainService,
        accessGroup: environment.keychainAccessGroup,
        backend: backend
    )
    return VaultStore(environment: environment, keychainStore: keychain)
}

@Suite(.enabled(if: LiveVaultConfiguration.fromEnvironment() != nil, "Live vault configuration unavailable"))
@MainActor
struct VaultStoreLiveTests {
    private let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("realcoffee-live-\(UUID().uuidString)", isDirectory: true)

    @Test
    func signsInSyncsAndListsTheSeededLogin() async throws {
        let configuration = try #require(LiveVaultConfiguration.fromEnvironment())
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = makeLiveStore(scratch: scratch)

        let outcome = try await store.signIn(
            baseUrl: configuration.baseUrl,
            email: configuration.email,
            masterPassword: configuration.password
        )
        guard case .unlocked = outcome else {
            Issue.record("expected an unlocked sign-in")
            return
        }
        _ = try await store.sync()

        #expect(store.status == .unlocked)
        #expect(store.items.count == 1)
        let item = try #require(store.items.first)
        #expect(item.name == "Apple E2E Login")
        #expect(item.login?.username == "apple-e2e-user")
    }

    @Test
    func wrongMasterPasswordFailsAndLeavesTheStoreSignedOut() async throws {
        let configuration = try #require(LiveVaultConfiguration.fromEnvironment())
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = makeLiveStore(scratch: scratch)

        await #expect(throws: (any Error).self) {
            try await store.signIn(
                baseUrl: configuration.baseUrl,
                email: configuration.email,
                masterPassword: configuration.password + "-wrong"
            )
        }

        #expect(store.status == .signedOut)
        #expect(store.items.isEmpty)
    }
}

private struct LiveWriteConfiguration {
    let baseUrl: String
    let email: String
    let password: String

    static func fromEnvironment() -> LiveWriteConfiguration? {
        let environment = ProcessInfo.processInfo.environment
        guard let baseUrl = environment["RC_VW_URL"], !baseUrl.isEmpty,
              let email = environment["RC_APPLE_E2E_WRITE_EMAIL"], !email.isEmpty,
              let password = environment["RC_APPLE_E2E_PASSWORD"], !password.isEmpty
        else {
            return nil
        }
        return LiveWriteConfiguration(baseUrl: baseUrl, email: email, password: password)
    }

    func shouldVerifyEnvironmentSync() throws -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RC_VW_BACKEND"] == "apple-live" || environment["GITHUB_JOB"] == "apple-live" else {
            return false
        }
        guard environment["RC_VW_BACKEND"] == "apple-live",
              environment["GITHUB_ACTIONS"] == "true",
              environment["GITHUB_JOB"] == "apple-live",
              environment["GITHUB_REPOSITORY"] == "nervouna/real-coffee",
              environment["RUNNER_ENVIRONMENT"] == "github-hosted",
              environment["RUNNER_OS"] == "macOS",
              environment["RUNNER_ARCH"] == "ARM64",
              let port = URLComponents(string: baseUrl)?.port, (1024...65535).contains(port),
              baseUrl == "http://127.0.0.1:\(port)",
              email.wholeMatch(of: /apple-e2e-write-[0-9a-f]{16}@example\.com/) != nil
        else {
            throw LiveWriteError.invalidHostedConfiguration
        }
        return true
    }
}

private let createdItemName = "Apple E2E Created"

private func newLiveLogin() -> NewFfiVaultItem {
    NewFfiVaultItem(
        organizationId: nil,
        folderId: nil,
        cipherType: .login,
        name: createdItemName,
        notes: nil,
        favorite: false,
        reprompt: nil,
        fields: [],
        login: FfiVaultLogin(
            username: "apple-e2e-created",
            password: nil,
            totp: nil,
            uris: [FfiVaultLoginUri(uri: "https://apple-e2e-created.example.test", matchType: nil)],
            passwordRevisionDate: nil,
            fido2Credentials: []
        ),
        secureNote: nil,
        card: nil,
        identity: nil,
        sshKey: nil
    )
}

@Suite(.enabled(if: LiveWriteConfiguration.fromEnvironment() != nil, "Live write configuration unavailable"))
@MainActor
struct VaultStoreLiveWriteTests {
    private let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("realcoffee-live-write-\(UUID().uuidString)", isDirectory: true)

    private func signedInStoreWithCreatedItem(
        _ configuration: LiveWriteConfiguration,
        backend: MockKeychainBackend = MockKeychainBackend()
    ) async throws -> VaultStore {
        let store = makeLiveStore(scratch: scratch.appendingPathComponent("writer"), backend: backend)
        let outcome = try await store.signIn(
            baseUrl: configuration.baseUrl,
            email: configuration.email,
            masterPassword: configuration.password
        )
        guard case .unlocked = outcome else {
            throw LiveWriteError.notUnlocked
        }
        let created = try await store.createItem(newLiveLogin())
        #expect(created.name == createdItemName)
        return store
    }

    @Test
    func createdItemReachesTheServer() async throws {
        let configuration = try #require(LiveWriteConfiguration.fromEnvironment())
        defer { try? FileManager.default.removeItem(at: scratch) }
        let verifyEnvironment = try configuration.shouldVerifyEnvironmentSync()
        let writer = try await signedInStoreWithCreatedItem(configuration)

        let reader = makeLiveStore(scratch: scratch.appendingPathComponent("reader"))
        let outcome = try await reader.signIn(
            baseUrl: configuration.baseUrl,
            email: configuration.email,
            masterPassword: configuration.password
        )
        guard case .unlocked = outcome else {
            Issue.record("expected an unlocked sign-in")
            return
        }
        _ = try await reader.sync()

        #expect(reader.items.map(\.name).contains(createdItemName))
        #expect(reader.items.first { $0.name == createdItemName }?.login?.username == "apple-e2e-created")

        guard verifyEnvironment else { return }
        do {
            try await verifyEnvironmentRoundTrip(configuration, writer: writer, reader: reader)
        } catch {
            Issue.record("Environment note sync or readback failed")
        }
    }

    private func verifyEnvironmentRoundTrip(
        _ configuration: LiveWriteConfiguration, writer: VaultStore, reader: VaultStore
    ) async throws {
        let source = "\u{FEFF}# header\r\n\r\nexport KEY = \"茶\r\n${HOST}\" # tail\r\nEMPTY=\r\nKEY='e\u{301}#='"
        let note = NewFfiVaultItem(
            organizationId: nil,
            folderId: nil,
            cipherType: .secureNote,
            name: "Project",
            notes: source,
            favorite: true,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: FfiVaultSecureNote(noteType: 0),
            card: nil,
            identity: nil,
            sshKey: nil
        )
        let created = try await writer.createItem(note)
        let savedExactly = created.notes?.utf8.elementsEqual(source.utf8) == true
        try #require(savedExactly)

        try await reader.sync()
        guard var synced = reader.publishedItem(for: created.id),
              reader.environmentMembership(for: created.id) != nil,
              var edited = synced.notes, edited.utf8.elementsEqual(source.utf8),
              let range = edited.range(of: "茶")
        else {
            Issue.record("Original environment note did not sync intact")
            return
        }
        edited.replaceSubrange(range, with: "changed")
        synced.notes = edited
        let updated = try await reader.updateItem(synced)
        let expected = source.replacingOccurrences(of: "茶", with: "changed")
        let updatedExactly = updated.id == created.id && updated.notes?.utf8.elementsEqual(expected.utf8) == true
        try #require(updatedExactly)

        let readback = makeLiveStore(scratch: scratch.appendingPathComponent("readback"))
        let outcome = try await readback.signIn(
            baseUrl: configuration.baseUrl,
            email: configuration.email,
            masterPassword: configuration.password
        )
        guard case .unlocked = outcome else { throw LiveWriteError.notUnlocked }
        try await readback.sync()
        guard let restored = readback.publishedItem(for: created.id),
              readback.environmentMembership(for: created.id) != nil,
              restored.favorite, restored.notes?.utf8.elementsEqual(expected.utf8) == true
        else {
            Issue.record("Edited environment note did not sync intact")
            return
        }
    }

    @Test
    func lockHidesItemsAndPasswordUnlockRestoresThem() async throws {
        let configuration = try #require(LiveWriteConfiguration.fromEnvironment())
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try await signedInStoreWithCreatedItem(configuration)

        try await store.lock()
        #expect(store.status == .locked)
        #expect(store.items.isEmpty)

        await #expect(throws: (any Error).self) {
            try await store.unlockWithPassword(configuration.password + "-wrong")
        }
        #expect(store.status == .locked)
        #expect(store.items.isEmpty)

        try await store.unlockWithPassword(configuration.password)
        #expect(store.status == .unlocked)
        #expect(store.items.map(\.name).contains(createdItemName))
    }

    @Test
    func signOutClearsTheStoreAndTheKeychain() async throws {
        let configuration = try #require(LiveWriteConfiguration.fromEnvironment())
        defer { try? FileManager.default.removeItem(at: scratch) }
        let backend = MockKeychainBackend()
        let store = try await signedInStoreWithCreatedItem(configuration, backend: backend)

        try await store.signOut()

        #expect(store.status == .signedOut)
        #expect(store.items.isEmpty)
        #expect(backend.itemCount == 0)
    }
}

private enum LiveWriteError: Error {
    case notUnlocked
    case invalidHostedConfiguration
}
