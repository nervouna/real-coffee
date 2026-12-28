import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct ItemEditorTests {
    @Test
    func cardBrandMatchesBitwardenPrefixes() {
        let cases: [(String, [String])] = [
            ("Visa", ["4"]),
            ("Mastercard", ["51", "55", "2221", "2720", " 2 22 1 "]),
            ("Amex", ["34", "37"]),
            ("Discover", ["6011", "65", "644", "649"]),
            ("Diners Club", ["300", "305", "36", "38"]),
            ("JCB", ["3528", "3589"]),
            ("Maestro", ["5018", "5020", "5038", "6304"]),
            ("UnionPay", ["62", "622126"]),
            ("RuPay", ["60", "6010", "81", "82"]),
        ]
        for (brand, numbers) in cases {
            for number in numbers {
                #expect(ItemEditorViewModel.cardBrand(for: number) == brand)
            }
        }
    }

    @Test
    func unknownAndIncompleteCardPrefixesHaveNoBrand() {
        let unknown = ["", " ", "9", "5", "222", "2220", "2721", "50", "56", "643", "306", "3527", "3590", "501", "04"]
        for number in unknown {
            #expect(ItemEditorViewModel.cardBrand(for: number) == nil)
        }
    }

    @Test(arguments: [String?.none, "", " ", "Other", "Custom"])
    @MainActor
    func savingACardKeepsItsBrandUnlessTheNumberChangesToAKnownBrand(stored: String?) async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        var item = TestFixtures.card(id: "card", name: "Test Card")
        item.card?.brand = stored
        harness.engine.storedItems = [item]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "fixture"
        )

        let editor = ItemEditorViewModel(editing: item)
        let original = editor.cardNumber
        #expect(editor.detectedCardBrand == "Visa")
        editor.name = "Renamed"
        let renamed = try #require(await editor.save(store: harness.store))
        #expect(renamed.card?.brand == stored)

        editor.cardNumber = "51"
        #expect(editor.detectedCardBrand == "Mastercard")
        editor.cardNumber = original
        let reverted = try #require(await editor.save(store: harness.store))
        #expect(reverted.card?.brand == stored)

        editor.cardNumber = "99"
        #expect(editor.detectedCardBrand == nil)
        let unknown = try #require(await editor.save(store: harness.store))
        #expect(unknown.card?.brand == stored)

        editor.cardNumber = " 60 11 "
        #expect(editor.detectedCardBrand == "Discover")
        let changed = try #require(await editor.save(store: harness.store))
        #expect(changed.card?.number == editor.cardNumber)
        #expect(changed.card?.brand == "Discover")
    }

    @Test
    @MainActor
    func itemEditorPreservesUntouchedMetadataAndCustomFields() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let existing = FfiVaultItem(
            id: "existing-1",
            organizationId: "org-99",
            folderId: nil,
            cipherType: .login,
            name: "GitHub",
            notes: "Initial note",
            favorite: false,
            reprompt: 1,
            fields: [
                FfiVaultField(name: "recovery", fieldType: .hidden, value: "code-999", linkedId: nil),
            ],
            login: FfiVaultLogin(
                username: "octocat",
                password: "OldPassword!1",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [FfiVaultLoginUri(uri: "https://github.com", matchType: nil)],
                passwordRevisionDate: "2026-01-01T00:00:00Z",
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil,
            sshKey: nil,
            passwordHistory: [
                FfiVaultPasswordHistory(password: "OlderPassword", lastUsedDate: "2025-01-01T00:00:00Z"),
            ],
            collectionIds: ["col-1"],
            revisionDate: "2026-10-01T00:00:00Z",
            creationDate: "2025-01-01T00:00:00Z",
            deletedDate: nil
        )
        harness.engine.storedItems = [existing]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let editor = ItemEditorViewModel(editing: existing)
        editor.name = "GitHub Enterprise"
        editor.loginPassword = "NewPassword!2026"

        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.name == "GitHub Enterprise")
        #expect(updated.organizationId == "org-99")
        #expect(updated.reprompt == 1)
        #expect(updated.collectionIds == ["col-1"])
        #expect(updated.passwordHistory.count == 1)
        #expect(updated.login?.password == "NewPassword!2026")
        #expect(updated.login?.passwordRevisionDate == "2026-01-01T00:00:00Z")
        #expect(updated.fields.count == 1)
        #expect(updated.fields.first?.fieldType == .hidden)
    }

    @Test
    @MainActor
    func nonDestructiveSecureNoteEditPreservesFieldsAndMetadata() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let stripeNote = TestFixtures.secureNote(
            id: "api-existing",
            name: "Stripe",
            notes: "STRIPE_ENV=production\nEndpoint: https://api.stripe.com",
            fields: [
                FfiVaultField(name: "type", fieldType: .text, value: "api_credential", linkedId: nil),
                FfiVaultField(name: "token", fieldType: .hidden, value: "sk_live_secret_9999", linkedId: nil),
                FfiVaultField(name: "custom_other", fieldType: .other(code: 9), value: "preserved", linkedId: nil),
            ],
            favorite: false
        )
        harness.engine.storedItems = [stripeNote]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let editor = ItemEditorViewModel(editing: stripeNote)
        editor.name = "Stripe Prod"
        editor.favorite = true

        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.name == "Stripe Prod")
        #expect(updated.favorite)
        #expect(updated.cipherType == .secureNote)
        #expect(updated.fields.count == 3)
        #expect(updated.fields[2].fieldType == .other(code: 9))
        #expect(updated.fields[1].name == "token")
        #expect(updated.fields[1].value == "sk_live_secret_9999")
    }

    @Test
    @MainActor
    func editorPreservesPasskeysAndSplitViewModelDeletesPasskeyWithoutLosingLoginFields() async throws {
        let harness = TestStoreHarness.make()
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
            rpId: "gist.github.com",
            userHandle: "dXNlci0y",
            userName: "octocat-gist",
            counter: "0",
            rpName: "Gist",
            userDisplayName: nil,
            discoverable: "true",
            creationDate: "2026-12-05T01:00:00Z"
        )
        let existing = FfiVaultItem(
            id: "gh-passkeys",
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
        editor.loginPassword = "UpdatedPassword!2"
        let edited = try #require(await editor.save(store: harness.store))
        #expect(edited.login?.password == "UpdatedPassword!2")
        #expect(edited.login?.fido2Credentials.count == 2)

        let splitViewModel = VaultSplitViewModel()
        await splitViewModel.deletePasskey(at: 0, from: edited, store: harness.store)
        #expect(splitViewModel.errorMessage == nil)

        let updated = try #require(harness.store.items.first(where: { $0.id == "gh-passkeys" }))
        #expect(updated.login?.username == "octocat")
        #expect(updated.login?.password == "UpdatedPassword!2")
        #expect(updated.login?.totp == "GEZDGNBVGY3TQOJQ")
        #expect(updated.login?.fido2Credentials == [passkeyTwo])
    }

    @Test
    @MainActor
    func newItemRepromptToggleBuildsOneWhenOnAndNilWhenOff() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let on = ItemEditorViewModel(creating: .login)
        #expect(!on.reprompt)
        on.name = "Guarded"
        on.reprompt = true
        let createdOn = try #require(await on.save(store: harness.store))
        #expect(createdOn.reprompt == 1)

        let off = ItemEditorViewModel(creating: .login)
        off.name = "Open"
        let createdOff = try #require(await off.save(store: harness.store))
        #expect(createdOff.reprompt == nil)
    }

    @Test
    @MainActor
    func editedItemRepromptToggleWritesZeroWhenTurnedOff() async throws {
        let updated = try await saveEdited(reprompt: 1) { editor in
            #expect(editor.reprompt)
            editor.reprompt = false
        }
        #expect(updated.reprompt == 0)
    }

    @Test
    @MainActor
    func editedItemRepromptToggleWritesOneWhenTurnedOn() async throws {
        let updated = try await saveEdited(reprompt: 0) { editor in
            #expect(!editor.reprompt)
            editor.reprompt = true
        }
        #expect(updated.reprompt == 1)
    }

    @Test(arguments: [UInt8?.none, UInt8?.some(2)])
    @MainActor
    func editedItemWithUntouchedRepromptToggleKeepsStoredValue(stored: UInt8?) async throws {
        let updated = try await saveEdited(reprompt: stored) { editor in
            editor.name = "Renamed"
        }
        #expect(updated.name == "Renamed")
        #expect(updated.reprompt == stored)
    }

    @Test
    @MainActor
    func repromptToggleChangesEditFingerprint() {
        var item = TestFixtures.login(id: "fp-1", name: "Fingerprint")
        item.reprompt = 1
        let editor = ItemEditorViewModel(editing: item)
        let initial = editor.editFingerprint
        editor.reprompt = false
        #expect(editor.editFingerprint != initial)
        editor.reprompt = true
        #expect(editor.editFingerprint == initial)
    }

    private static let passphraseProtectedKey = """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAaRO0ovY
8rypaBLnK3LvvDAAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAICToBKSZ1Nfwgtaw
tm0SF7C93gAqweFVI+jQO6zwyQ09AAAAkLZnf+EiPWgMmkKHFK6Tld2S682DC/dEG9p6gG
d/vgIQSmx2NU5SOXPUg7UwNYq/fd9uKbf7C0iPS8mCqHCXj3+WO+SNRsDiDDpUZ4un/Myk
bw/XAVzxUHPk13BQTkEGb3raT9clb0rx4Wa4HwZTL/BmhUWU291Un/RaDZR9ZeFt99e/YJ
j7d+KCyiRSpP1Sow==
-----END OPENSSH PRIVATE KEY-----
"""

    @Test
    @MainActor
    func generatingSshKeyFillsPublicKeyAndFingerprint() {
        let editor = ItemEditorViewModel(creating: .sshKey)
        #expect(editor.sshPublicKey == nil)
        editor.generateSshKey()
        #expect(editor.sshPublicKey?.hasPrefix("ssh-ed25519 ") == true)
        #expect(editor.sshFingerprint?.hasPrefix("SHA256:") == true)
        #expect(editor.sshKeyError == nil)
        #expect(editor.canSave)
    }

    @Test
    @MainActor
    func pastedSshKeyFillsPublicKeyAndFingerprint() throws {
        let generated = try RealCoffeeCore.generateSshKey()
        let editor = ItemEditorViewModel(creating: .sshKey)
        editor.setSshPrivateKey(generated.privateKey)
        #expect(editor.sshPublicKey == generated.publicKey)
        #expect(editor.sshFingerprint == generated.fingerprint)
        #expect(editor.canSave)
    }

    @Test
    @MainActor
    func sshKeyPastedAsOneLineIsRestored() throws {
        let generated = try RealCoffeeCore.generateSshKey()
        let oneLine = generated.privateKey
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
        let editor = ItemEditorViewModel(creating: .sshKey)
        editor.setSshPrivateKey(oneLine)
        #expect(editor.sshKeyError == nil)
        #expect(editor.sshFingerprint == generated.fingerprint)
        let squashed = generated.privateKey.split(whereSeparator: \.isNewline).joined()
        editor.setSshPrivateKey(squashed)
        #expect(editor.sshFingerprint == generated.fingerprint)
    }

    @Test
    @MainActor
    func unreadableSshKeyShowsErrorAndBlocksSave() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        for bad in ["not a key", Self.passphraseProtectedKey] {
            let editor = ItemEditorViewModel(creating: .sshKey)
            editor.name = "Server"
            editor.setSshPrivateKey(bad)
            #expect(editor.sshKeyError?.isEmpty == false)
            #expect(editor.sshPublicKey == nil)
            #expect(!editor.canSave)
            #expect(await editor.save(store: harness.store) == nil)
        }
        #expect(harness.engine.createdNewItems.isEmpty)
    }

    @Test
    @MainActor
    func replacingGoodSshKeyWithBadOneDropsStaleMaterial() throws {
        let editor = ItemEditorViewModel(creating: .sshKey)
        editor.generateSshKey()
        editor.setSshPrivateKey("garbage")
        #expect(editor.sshPublicKey == nil)
        #expect(editor.sshFingerprint == nil)
        #expect(!editor.canSave)
        editor.generateSshKey()
        editor.setSshPrivateKey("")
        #expect(editor.sshMaterial == nil)
        #expect(editor.sshKeyError == nil)
    }

    @Test
    @MainActor
    func savingSshKeyCreatesItemWithSshPartAndClearsSecret() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let editor = ItemEditorViewModel(creating: .sshKey, folderId: "folder-1")
        editor.name = "Server"
        editor.notes = "prod"
        editor.generateSshKey()
        let material = try #require(editor.sshMaterial)

        let saved = try #require(await editor.save(store: harness.store))
        let sent = try #require(harness.engine.createdNewItems.first)
        #expect(sent.cipherType == .sshKey)
        #expect(sent.folderId == "folder-1")
        #expect(sent.notes == "prod")
        #expect(sent.sshKey == material)
        #expect(sent.login == nil)
        #expect(saved.sshKey?.publicKey == material.publicKey)
        #expect(saved.sshKey?.keyFingerprint == material.fingerprint)
        #expect(editor.sshPrivateKey.isEmpty)
        #expect(editor.sshMaterial == nil)
    }

    @Test
    @MainActor
    func multiLineSshPrivateKeySurvivesUnchangedIntoSavedItem() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let generated = try RealCoffeeCore.generateSshKey()
        #expect(generated.privateKey.contains("\n"))
        let editor = ItemEditorViewModel(creating: .sshKey)
        editor.name = "Server"
        editor.setSshPrivateKey(generated.privateKey)
        #expect(editor.sshPrivateKey == generated.privateKey)

        _ = try #require(await editor.save(store: harness.store))
        let sent = try #require(harness.engine.createdNewItems.first)
        #expect(sent.sshKey?.privateKey == generated.privateKey)
        #expect(sent.sshKey?.privateKey.contains("\n") == true)
    }

    @Test
    @MainActor
    func cancelClearsSshSecret() {
        let editor = ItemEditorViewModel(creating: .sshKey)
        editor.generateSshKey()
        editor.cancel()
        #expect(editor.sshPrivateKey.isEmpty)
        #expect(editor.sshMaterial == nil)
    }

    @MainActor
    private func saveEdited(
        reprompt: UInt8?,
        change: (ItemEditorViewModel) -> Void
    ) async throws -> FfiVaultItem {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        var existing = TestFixtures.login(id: "reprompt-1", name: "Guarded")
        existing.reprompt = reprompt
        harness.engine.storedItems = [existing]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let editor = ItemEditorViewModel(editing: existing)
        change(editor)
        return try #require(await editor.save(store: harness.store))
    }
}
