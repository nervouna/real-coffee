import Foundation
import Security
import Testing
@testable import RealCoffeeKit

@Suite
struct FailedOperationSessionSaveTests {
    private static let refreshedSession = FfiSessionTokens(
        accessToken: "access-token-2",
        tokenType: "Bearer",
        refreshToken: "refresh-token-2",
        twoFactorToken: nil
    )

    private static let failure = FfiError.Network(message: "server unreachable")

    private static func newLogin() -> NewFfiVaultItem {
        NewFfiVaultItem(
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: "Never saved",
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: "alice",
                password: nil,
                totp: nil,
                uris: [],
                passwordRevisionDate: nil,
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil
        )
    }

    @MainActor
    private static func unlockedStore(
        _ fixture: SharedStoreFixture,
        engine: MockVaultEngine
    ) async throws -> VaultStore {
        let store = fixture.makeStore(engine: engine)
        try await fixture.signIn(store)
        return store
    }

    @Test
    @MainActor
    func aSyncThatRefreshesItsTokensAndThenFailsLeavesTheNewTokensInTheKeychain() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.sessionRefreshedBySync = Self.refreshedSession
        engine.syncFailure = Self.failure

        await #expect(throws: Self.failure) {
            try await store.sync()
        }

        #expect(try store.keychainStore.loadSessionTokens() == Self.refreshedSession)
    }

    @Test
    @MainActor
    func aMutationThatRefreshesItsTokensAndThenFailsLeavesTheNewTokensInTheKeychain() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.sessionRefreshedByWrites = Self.refreshedSession
        engine.createItemFailure = Self.failure

        await #expect(throws: Self.failure) {
            try await store.createItem(Self.newLogin())
        }

        #expect(try store.keychainStore.loadSessionTokens() == Self.refreshedSession)
    }

    @Test
    @MainActor
    func aRefreshAfterAFailedSyncThatRefreshedTheTokensKeepsTheEnginesTokens() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.sessionRefreshedBySync = Self.refreshedSession
        engine.syncFailure = Self.failure
        _ = try? await store.sync()
        engine.syncFailure = nil
        let attachCallsBefore = engine.attachSessionCalls

        _ = try await store.refreshIfChanged()

        #expect(engine.attachSessionCalls == attachCallsBefore)
        #expect(engine.sessionTokensSeenBySyncIfChanged == [Self.refreshedSession])
        #expect(try store.keychainStore.loadSessionTokens() == Self.refreshedSession)
    }

    @Test
    @MainActor
    func aFailingSaveAfterAFailedSyncStillSurfacesTheSyncsError() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.sessionRefreshedBySync = Self.refreshedSession
        engine.syncFailure = Self.failure
        fixture.keychainBackend.saveError = KeychainStoreError.osStatus(errSecParam)

        await #expect(throws: Self.failure) {
            try await store.sync()
        }
    }

    @Test
    @MainActor
    func aFailedSyncWhoseSaveOutlivesASignOutWritesNoSessionTokens() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        engine.sessionRefreshedBySync = Self.refreshedSession
        engine.syncFailure = Self.failure
        let refreshedExport = OneShotGate()
        defer { refreshedExport.open() }
        engine.holdNextSessionExport(at: refreshedExport) { $0 == Self.refreshedSession }

        let sync = Task { @MainActor in
            try await store.sync()
        }
        try await refreshedExport.waitUntilEntered()
        try await store.signOut()
        refreshedExport.open()
        _ = try? await sync.value

        #expect(store.status == .signedOut)
        #expect(try store.keychainStore.loadSessionTokens() == nil)
        #expect(try store.keychainStore.loadAccountMetadata() == nil)
    }

    @Test
    @MainActor
    func aFailedMutationNeverWritesTokensOverAnotherAccountsKeychainEntry() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = try await Self.unlockedStore(fixture, engine: engine)
        let foreign = FfiSessionTokens(
            accessToken: "access-token-bob",
            tokenType: "Bearer",
            refreshToken: "refresh-token-bob",
            twoFactorToken: nil
        )
        let bob = KeychainAccountMetadata(
            baseUrl: "https://vault.example",
            email: "bob@example.com",
            deviceId: "device-bob"
        )
        try store.keychainStore.saveAccountMetadata(bob)
        try store.keychainStore.saveSessionTokens(foreign)
        engine.sessionRefreshedByWrites = Self.refreshedSession
        engine.createItemFailure = Self.failure

        await #expect(throws: Self.failure) {
            try await store.createItem(Self.newLogin())
        }

        #expect(try store.keychainStore.loadSessionTokens() == foreign)
        #expect(try store.keychainStore.loadAccountMetadata() == bob)
    }
}
