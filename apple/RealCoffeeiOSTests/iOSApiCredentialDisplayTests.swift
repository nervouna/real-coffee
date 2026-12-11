import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSApiCredentialDisplayTests {
    private let today = Date(timeIntervalSince1970: 1_796_990_400)

    private func field(_ name: String, _ value: String, type: FfiFieldType = .text) -> FfiVaultField {
        FfiVaultField(name: name, fieldType: type, value: value, linkedId: nil)
    }

    private func apiItem(fields: [FfiVaultField] = [], notes: String? = nil) -> FfiVaultItem {
        iOSTestFixtures.login(
            id: "api-1",
            name: "Stripe",
            username: "key-id-1",
            password: "sk_live_secret",
            totp: "JBSWY3DPEHPK3PXP",
            uri: "https://api.stripe.com",
            fields: [field("Real Coffee kind", "api-credential"), field("Expires", "2026-12-20")] + fields,
            notes: notes,
            isApiCredential: true,
            apiCredentialExpiry: "2026-12-20"
        )
    }

    @Test
    func apiCredentialDetailShowsRowsTitledAndWithoutLoginParts() {
        let layout = iOSItemDetailLayout(item: apiItem(), today: today)
        #expect(layout.typeTitle == "API Credential")
        #expect(layout.apiCredentialRows.map(\.title) == ["Credential", "Key ID", "Endpoint", "Expires"])
        #expect(layout.apiCredentialRows.map(\.isSecret) == [true, false, false, false])
        #expect(layout.apiCredentialRows.map(\.isEndpoint) == [false, false, true, false])
        #expect(layout.apiCredentialRows.last?.note == "Expires in 9 days")
        #expect(layout.showsLoginSections == false)
    }

    @Test
    func detailRowsHideMarkerAndExpiresFieldsWhileUnknownFieldsShow() {
        let item = apiItem(
            fields: [field("region", "eu"), field("signing", "whsec_1", type: .hidden)],
            notes: "rotate yearly"
        )
        let layout = iOSItemDetailLayout(item: item, today: today)
        #expect(layout.customFields.map(\.name) == ["region", "signing"])
        #expect(layout.customFields.map(\.fieldType) == [.text, .hidden])
        #expect(layout.apiCredentialRows.map(\.title).filter { $0 == "Expires" }.count == 1)
    }

    @Test
    func ordinaryLoginKeepsLoginSectionsTitleAndAllFields() {
        let item = iOSTestFixtures.login(
            id: "l1",
            name: "Site",
            fields: [field("Real Coffee kind", "api-credential"), field("Expires", "2026-12-20")]
        )
        let layout = iOSItemDetailLayout(item: item, today: today)
        #expect(layout.typeTitle == "Login")
        #expect(layout.apiCredentialRows.isEmpty)
        #expect(layout.showsLoginSections)
        #expect(layout.customFields.map(\.name) == ["Real Coffee kind", "Expires"])
    }

    @Test
    func listRowUsesOwnIconAndLabel() {
        let item = apiItem()
        #expect(iOSVaultRowAppearance.systemImage(of: item) == "key.horizontal")
        #expect(iOSVaultRowAppearance.typeLabel(of: item) == "API Credential")
        let login = iOSTestFixtures.login(id: "l2", name: "Site")
        #expect(iOSVaultRowAppearance.systemImage(of: login) == "person.badge.key.fill")
        #expect(iOSVaultRowAppearance.typeLabel(of: login) == "Login")
    }

    @Test
    @MainActor
    func apiCredentialsChipExistsAndSectionSeparatesKinds() async throws {
        let chip = iOSVaultCategories.chips.first { $0.section == .apiCredentials }
        #expect(chip?.title == "API Credentials")
        #expect(chip?.systemImage == "key.horizontal")
        let titles = iOSVaultCategories.chips.map(\.title)
        #expect(titles.firstIndex(of: "Logins")! < titles.firstIndex(of: "API Credentials")!)

        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [apiItem(), iOSTestFixtures.login(id: "l3", name: "Site")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let model = VaultSplitViewModel()
        model.selectedSection = .apiCredentials
        #expect(model.filteredItems(in: harness.store).map(\.id) == ["api-1"])
        model.selectedSection = .logins
        #expect(model.filteredItems(in: harness.store).map(\.id) == ["l3"])
    }
}
