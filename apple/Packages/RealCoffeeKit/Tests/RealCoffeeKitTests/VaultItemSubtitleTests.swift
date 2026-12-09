import Foundation
import Testing
@testable import RealCoffeeKit

struct VaultItemSubtitleTests {
    private func item(
        type: FfiCipherType,
        notes: String? = nil,
        login: FfiVaultLogin? = nil,
        card: FfiVaultCard? = nil,
        identity: FfiVaultIdentity? = nil
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: "item",
            organizationId: nil,
            folderId: nil,
            cipherType: type,
            name: "Item",
            notes: notes,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: login,
            secureNote: nil,
            card: card,
            identity: identity,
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

    @Test func sshKeyAndOtherAreNil() {
        #expect(VaultItemSubtitle.text(for: item(type: .sshKey, notes: "private key")) == nil)
        #expect(VaultItemSubtitle.text(for: item(type: .other(code: 99), notes: "something")) == nil)
    }
}
