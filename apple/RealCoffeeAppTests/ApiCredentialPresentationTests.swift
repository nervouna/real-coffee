import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

struct ApiCredentialPresentationTests {
    private let today = Date(timeIntervalSince1970: 1_796_990_400)

    private func field(_ name: String, _ value: String, type: FfiFieldType = .text) -> FfiVaultField {
        FfiVaultField(name: name, fieldType: type, value: value, linkedId: nil)
    }

    private func apiItem(
        uri: String? = "https://api.stripe.com",
        expiry: String? = "2026-12-20",
        fields: [FfiVaultField] = []
    ) -> FfiVaultItem {
        TestFixtures.login(
            id: "api-1",
            name: "Stripe",
            username: "key-id-1",
            password: "sk_live_secret",
            uri: uri,
            fields: [field("Real Coffee kind", "api-credential")]
                + (expiry.map { [field("Expires", $0)] } ?? [])
                + fields,
            isApiCredential: true,
            apiCredentialExpiry: expiry
        )
    }

    @Test
    func apiCredentialRowsFollowTheDesign() {
        let rows = ApiCredentialPresentation.rows(for: apiItem(), today: today)
        #expect(rows.map(\.title) == ["Credential", "Key ID", "Endpoint", "Expires"])
        #expect(rows.map(\.value) == ["sk_live_secret", "key-id-1", "https://api.stripe.com", "2026-12-20"])
        #expect(rows.map(\.isSecret) == [true, false, false, false])
        #expect(rows.map(\.isEndpoint) == [false, false, true, false])
        #expect(rows.last?.note == "Expires in 9 days")
    }

    @Test
    func emptyPartsProduceNoRows() {
        let item = TestFixtures.login(
            id: "api-2",
            name: "Bare",
            username: nil,
            password: "",
            isApiCredential: true
        )
        #expect(ApiCredentialPresentation.rows(for: item, today: today).isEmpty)
    }

    @Test
    func expiryNoteOnlyWhenPastOrWithinThirtyDays() {
        let far = ApiCredentialPresentation.rows(for: apiItem(expiry: "2027-06-01"), today: today)
        #expect(far.last?.value == "2027-06-01")
        #expect(far.last?.note == nil)
        let past = ApiCredentialPresentation.rows(for: apiItem(expiry: "2026-12-01"), today: today)
        #expect(past.last?.note == "Expired")
    }

    @Test
    func missingExpiryHasNoExpiresRow() {
        let rows = ApiCredentialPresentation.rows(for: apiItem(expiry: nil), today: today)
        #expect(rows.map(\.title) == ["Credential", "Key ID", "Endpoint"])
    }

    @Test
    func detailFieldsHideMarkerAndExpiresButKeepUnknownFields() {
        let item = apiItem(fields: [
            field("region", "eu"),
            field("signing", "whsec_123", type: .hidden),
        ])
        let names = ApiCredentialPresentation.detailFields(of: item).map(\.name)
        #expect(names == ["region", "signing"])
    }

    @Test
    func unparseableExpiresFieldStaysVisible() {
        let item = apiItem(expiry: nil, fields: [field("Expires", "soon")])
        #expect(ApiCredentialPresentation.detailFields(of: item).map(\.name) == ["Expires"])
    }

    @Test
    func plainLoginKeepsEveryFieldAndItsOwnPresentation() {
        let login = TestFixtures.login(
            id: "login-1",
            name: "GitHub",
            fields: [field("Real Coffee kind", "api-credential"), field("Expires", "2026-12-20")]
        )
        #expect(ApiCredentialPresentation.detailFields(of: login).count == 2)
        #expect(ApiCredentialPresentation.typeTitle(of: login) == "Login")
        #expect(ApiCredentialPresentation.systemImage(of: login) == "person.badge.key.fill")
    }

    @Test
    func apiCredentialHasItsOwnTitleAndIcon() {
        #expect(ApiCredentialPresentation.typeTitle(of: apiItem()) == "API Credential")
        #expect(ApiCredentialPresentation.systemImage(of: apiItem()) == "key.horizontal")
    }

    @Test
    func apiCredentialHasNoTotpOrPasskeyParts() {
        #expect(ApiCredentialPresentation.showsLoginOnlyParts(of: apiItem()) == false)
        #expect(ApiCredentialPresentation.showsLoginOnlyParts(of: TestFixtures.login(id: "l", name: "L")))
    }
}
