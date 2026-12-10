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
private func makeLiveStore(scratch: URL) -> VaultStore {
    let environment = AppEnvironment(
        appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
        keychainService: "io.damao.realcoffee.live-test",
        keychainAccessGroup: nil,
        storagePaths: StoragePaths(baseDirectory: scratch, source: .custom)
    )
    let keychain = KeychainStore(
        service: environment.keychainService,
        accessGroup: environment.keychainAccessGroup,
        backend: MockKeychainBackend()
    )
    return VaultStore(environment: environment, keychainStore: keychain)
}

@Suite(.enabled(if: LiveVaultConfiguration.fromEnvironment() != nil))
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
