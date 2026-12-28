import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSItemEditorTests {
    @Test
    @MainActor
    func everyEditorFieldChangesTheEditFingerprintSoTypingCountsAsActivity() {
        let login = ItemEditorViewModel(creating: .login)
        var seen: Set<Int> = [login.editFingerprint]
        let mutations: [(ItemEditorViewModel) -> Void] = [
            { $0.name = "GitHub" },
            { $0.notes = "note" },
            { $0.loginUsername = "octocat" },
            { $0.loginPassword = "hunter2" },
            { $0.loginTotp = "JBSWY3DPEHPK3PXP" },
            { $0.loginUris[0].uri = "https://github.com" },
            { $0.addCustomField() },
            { $0.favorite = true },
            { $0.cardNumber = "4111" },
            { $0.identityEmail = "a@example.com" },
        ]
        for mutate in mutations {
            mutate(login)
            #expect(seen.insert(login.editFingerprint).inserted)
        }
        #expect(login.editFingerprint == login.editFingerprint)
    }

    @Test
    @MainActor
    func itemEditorCreatesLoginCardIdentityAndSecureNote() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let loginEditor = ItemEditorViewModel(creating: .login)
        loginEditor.name = "GitHub"
        loginEditor.loginUsername = "octocat"
        loginEditor.loginPassword = "Str0ng!Login#2026"
        loginEditor.loginUris = [EditableLoginUri(uri: "https://github.com")]
        let login = try #require(await loginEditor.save(store: harness.store))
        #expect(login.cipherType == .login)
        #expect(login.login?.username == "octocat")

        let cardEditor = ItemEditorViewModel(creating: .card)
        cardEditor.name = "Work Card"
        #expect(cardEditor.detectedCardBrand == nil)
        cardEditor.cardNumber = "5555444433332222"
        #expect(cardEditor.detectedCardBrand == "Mastercard")
        let card = try #require(await cardEditor.save(store: harness.store))
        #expect(card.cipherType == .card)
        #expect(card.card?.brand == "Mastercard")

        let identityEditor = ItemEditorViewModel(creating: .identity)
        identityEditor.name = "Work Identity"
        identityEditor.identityFirstName = "Alice"
        identityEditor.identityEmail = "alice@work.example"
        let identity = try #require(await identityEditor.save(store: harness.store))
        #expect(identity.cipherType == .identity)
        #expect(identity.identity?.email == "alice@work.example")

        let noteEditor = ItemEditorViewModel(creating: .secureNote)
        noteEditor.name = "SSH Recovery"
        noteEditor.notes = "Backup details"
        let note = try #require(await noteEditor.save(store: harness.store))
        #expect(note.cipherType == .secureNote)
        #expect(note.notes == "Backup details")
    }

    @Test
    @MainActor
    func editorPreservesPasskeysAndSplitViewModelDeletesPasskeyOniOS() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let passkeyOne = FfiVaultFido2Credential(
            credentialId: "11111111-1111-4111-8111-111111111111",
            keyType: "public-key",
            keyAlgorithm: "ECDSA",
            keyCurve: "P-256",
            keyValue: "dGVzdC1rZXktMQ",
            rpId: "github.com",
            userHandle: "dXNlci0x",
            userName: "octocat",
            counter: "0",
            rpName: "GitHub",
            userDisplayName: "Octocat",
            discoverable: "true",
            creationDate: "2026-12-05T00:00:00Z"
        )
        let passkeyTwo = FfiVaultFido2Credential(
            credentialId: "22222222-2222-4222-8222-222222222222",
            keyType: "public-key",
            keyAlgorithm: "ECDSA",
            keyCurve: "P-256",
            keyValue: "dGVzdC1rZXktMg",
            rpId: "example.org",
            userHandle: "dXNlci0y",
            userName: "alice",
            counter: "0",
            rpName: "Example",
            userDisplayName: nil,
            discoverable: "true",
            creationDate: "2026-12-05T01:00:00Z"
        )
        let existing = FfiVaultItem(
            id: "ios-passkeys",
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: "GitHub",
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: "octocat",
                password: "OldPassword!1",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [FfiVaultLoginUri(uri: "https://github.com", matchType: nil)],
                passwordRevisionDate: nil,
                fido2Credentials: [passkeyOne, passkeyTwo]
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
        harness.engine.storedItems = [existing]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let editor = ItemEditorViewModel(editing: existing)
        editor.loginPassword = "NewPassword!2"
        let edited = try #require(await editor.save(store: harness.store))
        #expect(edited.login?.fido2Credentials.count == 2)

        let splitViewModel = VaultSplitViewModel()
        await splitViewModel.deletePasskey(at: 0, from: edited, store: harness.store)
        #expect(splitViewModel.errorMessage == nil)

        let updated = try #require(harness.store.items.first(where: { $0.id == "ios-passkeys" }))
        #expect(updated.login?.username == "octocat")
        #expect(updated.login?.password == "NewPassword!2")
        #expect(updated.login?.totp == "GEZDGNBVGY3TQOJQ")
        #expect(updated.login?.fido2Credentials == [passkeyTwo])
    }
}
