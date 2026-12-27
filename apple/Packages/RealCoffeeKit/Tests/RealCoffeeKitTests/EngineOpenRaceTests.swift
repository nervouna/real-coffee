import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct EngineOpenRaceTests {
    private static let masterPassword = "MasterPassword!2026"

    private static func login(_ id: String) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: id,
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: "alice",
                password: "password-\(id)",
                totp: nil,
                uris: [],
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

    private static func lockedOpening(like signedIn: MockVaultEngine) -> MockVaultEngine {
        let opened = MockVaultEngine()
        opened.currentStatus = .locked
        opened.storedProfile = signedIn.storedProfile
        opened.storedSessionTokens = signedIn.storedSessionTokens
        opened.storedItems = [login("old")]
        opened.serverItems = [MockVaultEngine.sshItem("new")]
        opened.storedSshPrivateKeys = ["new": "ssh-key-new"]
        return opened
    }

    @Test
    @MainActor
    func aRefreshWhoseEngineOpeningEndsAfterAnUnlockKeepsTheUnlockedEngineAndShowsWhatItFetched() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let signedIn = MockVaultEngine()
        try await fixture.signIn(fixture.makeStore(engine: signedIn))
        let refreshOpening = Self.lockedOpening(like: signedIn)
        let unlockOpening = Self.lockedOpening(like: signedIn)
        let factoryGate = OneShotGate(holdsFirstPassOnly: true)
        defer { factoryGate.open() }
        let store = fixture.makeStore(opening: [refreshOpening, unlockOpening], factoryGate: factoryGate)

        let refresh = Task { @MainActor in
            try await store.refreshIfChanged()
        }
        try await factoryGate.waitUntilEntered()
        try await store.unlockWithPassword(Self.masterPassword)
        #expect(store.items.map(\.id) == ["old"])
        factoryGate.open()

        #expect(try await refresh.value)
        #expect(store.status == .unlocked)
        #expect(store.items.map(\.id) == ["new"])
        #expect(try await store.sshPrivateKey(forItemId: "new") == "ssh-key-new")
        #expect(factoryGate.enteredCount == 2)
    }

    @Test
    @MainActor
    func aRefreshThatFailsToOpenTheEngineLeavesTheSyncSlotFreeForTheNextSync() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let engine = MockVaultEngine()
        let store = fixture.makeStore(engine: engine)
        try await store.bootstrap()

        await #expect(throws: FfiError.SignedOut) {
            try await store.refreshIfChanged()
        }

        #expect(!store.syncInProgress)
        try await fixture.signIn(store)
        _ = try await store.sync()
        #expect(engine.syncCallCount == 1)
        #expect(!store.syncInProgress)
    }
}
