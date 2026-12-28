import Foundation
import Testing
@testable import RealCoffeeKit

struct VaultItemSubtitleTests {
    private func item(
        type: FfiCipherType,
        notes: String? = nil,
        login: FfiVaultLogin? = nil,
        card: FfiVaultCard? = nil,
        identity: FfiVaultIdentity? = nil,
        sshKey: FfiVaultSshKey? = nil,
        fields: [FfiVaultField] = [],
        reprompt: UInt8? = nil
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: "item",
            organizationId: nil,
            folderId: nil,
            cipherType: type,
            name: "Item",
            notes: notes,
            favorite: false,
            reprompt: reprompt,
            fields: fields,
            login: login,
            secureNote: nil,
            card: card,
            identity: identity,
            sshKey: sshKey,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    private func login(username: String?, uris: [String?] = []) -> FfiVaultLogin {
        FfiVaultLogin(
            username: username,
            password: "Secret!123",
            totp: nil,
            uris: uris.map { FfiVaultLoginUri(uri: $0, matchType: nil) },
            passwordRevisionDate: nil,
            fido2Credentials: []
        )
    }

    private func card(cardholder: String?, brand: String?) -> FfiVaultCard {
        FfiVaultCard(
            cardholderName: cardholder,
            brand: brand,
            number: "4111111111111111",
            expMonth: "12",
            expYear: "2030",
            code: "123"
        )
    }

    private func identity(first: String? = nil, last: String? = nil, email: String? = nil) -> FfiVaultIdentity {
        FfiVaultIdentity(
            title: nil,
            firstName: first,
            middleName: nil,
            lastName: last,
            address1: nil,
            address2: nil,
            address3: nil,
            city: nil,
            state: nil,
            postalCode: nil,
            country: nil,
            company: nil,
            email: email,
            phone: nil,
            ssn: "123-45-6789",
            username: nil,
            passportNumber: nil,
            licenseNumber: nil
        )
    }

    @Test func cardWithoutCardholderShowsBrandAndNoDigit() {
        let text = VaultItemSubtitle.text(for: item(type: .card, card: card(cardholder: nil, brand: "Visa")))
        #expect(text == "Visa")
        #expect(text?.contains(where: \.isNumber) == false)
    }

    @Test func cardWithCardholderShowsCardholder() {
        let text = VaultItemSubtitle.text(for: item(type: .card, card: card(cardholder: "Alice", brand: "Visa")))
        #expect(text == "Alice")
    }

    @Test func cardWithoutCardholderOrBrandIsNil() {
        #expect(VaultItemSubtitle.text(for: item(type: .card, card: card(cardholder: " ", brand: nil))) == nil)
    }

    @Test func loginWithEmptyUsernameShowsFirstUri() {
        let text = VaultItemSubtitle.text(
            for: item(type: .login, login: login(username: "", uris: [nil, "https://example.com", "https://other.example"]))
        )
        #expect(text == "https://example.com")
    }

    @Test func loginWithUsernameShowsUsername() {
        let text = VaultItemSubtitle.text(
            for: item(type: .login, login: login(username: "alice", uris: ["https://example.com"]))
        )
        #expect(text == "alice")
    }

    @Test func secureNoteSkipsBlankLeadingLines() {
        let text = VaultItemSubtitle.text(for: item(type: .secureNote, notes: "\n  \nfirst line\nsecond"))
        #expect(text == "first line")
    }

    @Test func dotenvCountsOccurrencesInsteadOfShowingSource() {
        let single = item(type: .secureNote, notes: "REGION=west")
        let multiple = item(type: .secureNote, notes: "# heading\r\nexport REGION='east'\r\nREGION=\nOTHER=北", reprompt: 0)
        #expect(VaultItemSubtitle.text(for: single) == "1 variable")
        #expect(VaultItemSubtitle.text(for: multiple) == "3 variables")
        let loginNote = item(type: .login, notes: "REGION=west")
        #expect(VaultItemSubtitle.text(for: loginNote) == "REGION=west")
    }

    @Test func invalidOrProtectedDotenvShowsNeitherSourceNorCount() {
        let fields = [field("Other", "extra", .text)]
        for notes in ["# heading\nBAD-NAME=value", "REGION='open", "preface\nREGION=east"] {
            let invalid = item(type: .secureNote, notes: notes, fields: fields)
            #expect(VaultItemSubtitle.text(for: invalid) == nil)
        }
        let guarded = item(type: .secureNote, notes: "REGION=east", fields: fields, reprompt: 1)
        #expect(VaultItemSubtitle.text(for: guarded) == nil)
    }

    @Test func dotenvRangesIndexTheOriginalUTF8Bytes() throws {
        let source = "\u{FEFF}# 中文\r\nexport CITY='北京' # ☕️\r\nNEXT=🎈"
        let analysis = analyzeDotenv(source: source)
        #expect(analysis.kind == .complete)
        try #require(analysis.occurrences.count == 2)
        try #require(analysis.comments.count == 2)
        let first = analysis.occurrences[0]
        let second = analysis.occurrences[1]
        let bytes = Array(source.utf8)
        let spans = [analysis.comments[0], first.name, first.valueToken, first.value, analysis.comments[1], second.name, second.value]
        var tokens: [String] = []
        for span in spans {
            let start = try #require(Int(exactly: span.start))
            let end = try #require(Int(exactly: span.endExclusive))
            try #require(start <= end && end <= bytes.count)
            tokens.append(String(decoding: bytes[start..<end], as: UTF8.self))
        }
        #expect(tokens == ["# 中文", "CITY", "'北京'", "北京", "# ☕️", "NEXT", "🎈"])
    }

    @Test func secureNoteWithOnlyBlankLinesIsNil() {
        #expect(VaultItemSubtitle.text(for: item(type: .secureNote, notes: " \n\n")) == nil)
    }

    @Test func identityWithOnlyEmailShowsEmail() {
        let text = VaultItemSubtitle.text(for: item(type: .identity, identity: identity(email: "a@example.com")))
        #expect(text == "a@example.com")
    }

    @Test func identityShowsFullNameBeforeEmail() {
        let text = VaultItemSubtitle.text(
            for: item(type: .identity, identity: identity(first: "Alice", last: "Liddell", email: "a@example.com"))
        )
        #expect(text == "Alice Liddell")
    }

    @Test func otherKindIsNil() {
        #expect(VaultItemSubtitle.text(for: item(type: .other(code: 99), notes: "something")) == nil)
    }

    @Test func sshKeyShowsNotesFirstLine() {
        #expect(VaultItemSubtitle.text(for: item(type: .sshKey, notes: "\nkey for host\nmore")) == "key for host")
    }

    @Test func sshKeyWithFingerprintShowsFingerprintBeforeNotesAndFields() {
        let key = FfiVaultSshKey(publicKey: "ssh-ed25519 AAAAC3Nza", keyFingerprint: " SHA256:abc123 ")
        let fields = [field("T", "field value", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .sshKey, notes: "key for host", sshKey: key, fields: fields)) == "SHA256:abc123")
    }

    @Test func sshKeyWithBlankFingerprintFallsBackToNotes() {
        let key = FfiVaultSshKey(publicKey: "ssh-ed25519 AAAAC3Nza", keyFingerprint: " ")
        #expect(VaultItemSubtitle.text(for: item(type: .sshKey, notes: "key for host", sshKey: key)) == "key for host")
    }

    @Test func sshKeyWithoutNotesOrFieldsIsNil() {
        #expect(VaultItemSubtitle.text(for: item(type: .sshKey)) == nil)
    }

    @Test func secureNoteWithEmptyNotesShowsTextField() {
        let text = VaultItemSubtitle.text(
            for: item(type: .secureNote, notes: " ", fields: [field("Key", "abc", .text)])
        )
        #expect(text == "abc")
    }

    @Test func secureNoteWithOnlyHiddenFieldIsNil() {
        #expect(VaultItemSubtitle.text(for: item(type: .secureNote, fields: [field("Key", "secret", .hidden)])) == nil)
    }

    @Test func booleanAndLinkedFieldsAreNeverUsed() {
        let fields = [field("A", "true", .boolean), field("B", "username", .linked), field("C", "  ", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .secureNote, fields: fields)) == nil)
    }

    @Test func firstTextFieldSkipsHiddenAndEmptyOnes() {
        let fields = [field("H", "secret", .hidden), field("E", " ", .text), field("T", " value ", .text), field("U", "later", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .secureNote, fields: fields)) == "value")
    }

    @Test func loginWithoutUsernameOrUriShowsNotesThenTextField() {
        let bare = login(username: nil, uris: [nil])
        let fields = [field("H", "secret", .hidden), field("T", "field value", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .login, notes: "\nnote line\nx", login: bare, fields: fields)) == "note line")
        #expect(VaultItemSubtitle.text(for: item(type: .login, login: bare, fields: fields)) == "field value")
        #expect(VaultItemSubtitle.text(for: item(type: .login, login: bare, fields: [fields[0]])) == nil)
    }

    private func apiCredential(expiry: String? = nil, extraFields: [FfiVaultField] = []) throws -> FfiVaultItem {
        let built = try newApiCredentialItem(
            name: "Deploy token",
            login: login(username: nil),
            expiry: expiry,
            extraFields: extraFields
        )
        var credential = item(type: built.cipherType, login: built.login, fields: built.fields)
        credential.isApiCredential = true
        credential.apiCredentialExpiry = expiry
        return credential
    }

    @Test func apiCredentialWithOnlyMarkerHasNoSubtitle() throws {
        let credential = try apiCredential()
        #expect(VaultItemSubtitle.text(for: credential) == nil)
    }

    @Test func apiCredentialShowsFirstOrdinaryTextFieldAfterMarker() throws {
        let credential = try apiCredential(extraFields: [field("Environment", " Production ", .text)])
        #expect(VaultItemSubtitle.text(for: credential) == "Production")
    }

    @Test func apiCredentialPrefersFirstNotesLineToFields() throws {
        var credential = try apiCredential(extraFields: [field("Environment", "Production", .text)])
        credential.notes = "\nDeployments\nsecond"
        #expect(VaultItemSubtitle.text(for: credential) == "Deployments")
    }

    @Test func repromptApiCredentialNeverFallsBackToNotesOrFields() throws {
        var credential = try apiCredential(extraFields: [field("Environment", "Production", .text)])
        credential.notes = "Deployments"
        credential.reprompt = 1
        #expect(VaultItemSubtitle.text(for: credential) == nil)
        credential.login = login(username: "Key ID")
        #expect(VaultItemSubtitle.text(for: credential) == "Key ID")
    }

    @Test func apiCredentialSkipsOnlyFirstRecognizedExpiryTextField() throws {
        let name = apiCredentialExpiresName()
        var credential = try apiCredential(expiry: "2031-04-01")
        #expect(VaultItemSubtitle.text(for: credential) == nil)
        credential.fields[1].name = name.uppercased()
        credential.fields.insert(field(name, "hidden", .hidden), at: 0)
        credential.fields.append(field(name, "second", .text))
        #expect(VaultItemSubtitle.text(for: credential) == "second")
    }

    @Test func expiryWithoutParsedMetadataRemainsOrdinaryText() throws {
        let name = apiCredentialExpiresName()
        let credential = try apiCredential(extraFields: [field(name, "Next summer", .text)])
        #expect(VaultItemSubtitle.text(for: credential) == "Next summer")
        let plain = item(type: .login, fields: [field(name, "2031-04-01", .text)])
        #expect(VaultItemSubtitle.text(for: plain) == "2031-04-01")
    }

    @Test func markerRequiresExactNameAndValueOnLogin() throws {
        let name = apiCredentialMarkerName()
        let value = apiCredentialMarkerValue()
        let otherValue = try apiCredential(extraFields: [field(name, "custom", .text)])
        #expect(VaultItemSubtitle.text(for: otherValue) == "custom")
        let otherName = try apiCredential(extraFields: [field(name.lowercased(), value, .text)])
        #expect(VaultItemSubtitle.text(for: otherName) == value)
        let note = item(type: .secureNote, fields: [field(name, value, .text)])
        #expect(VaultItemSubtitle.text(for: note) == value)
    }

    @Test func kindFieldsComeBeforeNotesAndFields() {
        let fields = [field("T", "field value", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .login, notes: "note", login: login(username: "alice"), fields: fields)) == "alice")
        #expect(VaultItemSubtitle.text(for: item(type: .card, notes: "note", card: card(cardholder: nil, brand: "Visa"), fields: fields)) == "Visa")
        #expect(VaultItemSubtitle.text(for: item(type: .identity, notes: "note", identity: identity(), fields: fields)) == "note")
    }

    @Test func passwordsAndNumbersAreNeverUsed() {
        let text = VaultItemSubtitle.text(for: item(type: .login, login: login(username: nil)))
        #expect(text == nil)
        #expect(VaultItemSubtitle.text(for: item(type: .card, card: card(cardholder: nil, brand: nil))) == nil)
    }

    @Test func repromptSecureNoteShowsNoNotesOrFieldText() {
        let fields = [field("T", "field value", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .secureNote, notes: "secret note", fields: fields, reprompt: 1)) == nil)
    }

    @Test func repromptLoginWithoutUsernameOrUriShowsNoNotes() {
        let bare = login(username: nil, uris: [nil])
        let fields = [field("T", "field value", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .login, notes: "secret note", login: bare, fields: fields, reprompt: 1)) == nil)
    }

    @Test func repromptLoginWithUsernameShowsUsername() {
        let fields = [field("T", "field value", .text)]
        #expect(VaultItemSubtitle.text(for: item(type: .login, notes: "note", login: login(username: "alice"), fields: fields, reprompt: 1)) == "alice")
    }

    @Test func zeroRepromptKeepsNotesFallback() {
        #expect(VaultItemSubtitle.text(for: item(type: .secureNote, notes: "note", reprompt: 0)) == "note")
    }

    private func field(_ name: String, _ value: String?, _ type: FfiFieldType) -> FfiVaultField {
        FfiVaultField(name: name, fieldType: type, value: value, linkedId: nil)
    }
}
