import Foundation
import Testing
@testable import RealCoffeeKit

private func makeLoginItem(
    id: String,
    name: String,
    username: String?,
    password: String?,
    totp: String?,
    uri: String?
) -> FfiVaultItem {
    let uris = uri.map { [FfiVaultLoginUri(uri: $0, matchType: nil)] } ?? []
    return FfiVaultItem(
        id: id,
        organizationId: nil,
        folderId: nil,
        cipherType: .login,
        name: name,
        notes: nil,
        favorite: false,
        reprompt: nil,
        fields: [],
        login: FfiVaultLogin(
            username: username,
            password: password,
            totp: totp,
            uris: uris,
            passwordRevisionDate: nil,
            fido2Credentials: []
        ),
        secureNote: nil,
        card: nil,
        identity: nil,
        passwordHistory: [],
        collectionIds: [],
        revisionDate: nil,
        creationDate: nil,
        deletedDate: nil
    )
}

@Suite
struct RealCoffeeKitTests {
    @Test
    func coreVersionAndGenerators() throws {
        #expect(RealCoffeeCore.coreVersion() == coreVersion())
        #expect(!coreVersion().isEmpty)

        let password = try RealCoffeeCore.generatePassword(
            FfiPasswordOptions(
                length: 24,
                uppercase: .atLeast(2),
                lowercase: .atLeast(2),
                digits: .atLeast(2),
                symbols: .atLeast(2),
                excludeAmbiguous: true
            )
        )
        #expect(password.count == 24)
        #expect(!password.contains("0"))
        #expect(!password.contains("O"))
        #expect(!password.contains("l"))
        #expect(!password.contains("I"))

        let passphrase = try RealCoffeeCore.generatePassphrase(
            FfiPassphraseOptions(
                wordCount: 5,
                separator: "-",
                capitalize: true,
                includeNumber: true
            )
        )
        #expect(passphrase.split(separator: "-").count == 5)
    }

    @Test
    func totpRfc6238Vectors() throws {
        let secret = "otpauth://totp/Example:alice@google.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&algorithm=SHA1&digits=8&period=30"
        let totp = try RealCoffeeCore.generateTotp(secret: secret, timestampSecs: 59)
        #expect(totp.code == "94287082")
        #expect(totp.periodSeconds == 30)
        #expect(totp.remainingSeconds == 1)

        let now = try RealCoffeeCore.generateTotpNow(secret: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        #expect(now.code.count == 6)
    }

    @Test
    func apiKeyNoteBuildAndExtract() throws {
        let newNote = try RealCoffeeCore.buildApiKeyItem(
            NewFfiApiKeyNote(
                name: "OpenAI",
                credential: "sk-proj-1234567890abcdef",
                credentialFieldName: nil,
                extraFields: [
                    NewFfiApiKeyField(name: "org", value: "org-123", secret: false),
                ],
                notes: "Production token",
                folderId: nil,
                favorite: true
            )
        )
        #expect(newNote.cipherType == .secureNote)

        let item = FfiVaultItem(
            id: "note-1",
            organizationId: newNote.organizationId,
            folderId: newNote.folderId,
            cipherType: newNote.cipherType,
            name: newNote.name,
            notes: newNote.notes,
            favorite: newNote.favorite,
            reprompt: newNote.reprompt,
            fields: newNote.fields,
            login: newNote.login,
            secureNote: newNote.secureNote,
            card: newNote.card,
            identity: newNote.identity,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
        #expect(RealCoffeeCore.isApiKeyNote(item))
        let extracted = RealCoffeeCore.extractApiKeyNote(item)
        #expect(extracted != nil)
        #expect(extracted?.itemId == "note-1")
        #expect(extracted?.fields.first?.maskedValue == "sk-p••••cdef")
    }

    @Test
    func uriMatchingFuzzySearchAndWatchtower() {
        let github = makeLoginItem(
            id: "1",
            name: "GitHub",
            username: "octocat",
            password: "password123",
            totp: nil,
            uri: "https://github.com/login"
        )
        let gitlab = makeLoginItem(
            id: "2",
            name: "GitLab",
            username: "tanuki",
            password: "password123",
            totp: "GEZDGNBVGY3TQOJQ",
            uri: "https://gitlab.com/users/sign_in"
        )
        let items = [gitlab, github]

        let matched = RealCoffeeCore.matchingItems(items, targetUri: "https://gist.github.com/octocat")
        #expect(matched.map(\.id) == ["1"])

        let hits = RealCoffeeCore.searchItems(
            items,
            query: "git",
            contextUri: "https://github.com/settings"
        )
        #expect(hits.count == 2)
        #expect(hits.first?.item.id == "1")
        #expect(hits.first?.domainMatched == true)

        let report = RealCoffeeCore.analyzeVault(items)
        #expect(report.totalLogins == 2)
        #expect(report.weakPasswords.count == 2)
        #expect(report.reusedPasswordGroups.count == 1)
        #expect(report.reusedItemCount == 2)
        #expect(report.missingTwoFactor.map(\.itemId) == ["1"])
    }

    @Test
    func vaultEngineSqliteCreationAndLockState() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("real-coffee-kit-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("vault.sqlite").path
        let engine = try RealCoffeeCore.openEngine(
            dbPath: dbPath,
            baseUrl: "https://vault.example",
            deviceId: "swift-test-device",
            deviceName: "RealCoffeeKitTests"
        )

        #expect(engine.status() == .signedOut)
        #expect(FileManager.default.fileExists(atPath: dbPath))
        #expect(throws: FfiError.SignedOut) {
            try engine.lock()
        }
        #expect(throws: FfiError.SignedOut) {
            _ = try engine.listItems()
        }
    }
}
