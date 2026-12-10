import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSGeneratorAndWatchtowerTests {
    @Test
    @MainActor
    func generatorProducesPasswordPassphraseStrengthAndCopiesToPasteboard() {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let suiteName = "iOSGeneratorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vm = GeneratorViewModel(defaults: defaults)
        vm.mode = .password
        vm.length = 22
        vm.includeUppercase = true
        vm.includeLowercase = true
        vm.includeDigits = true
        vm.includeSymbols = true
        vm.excludeAmbiguous = true
        vm.regenerate()

        #expect(vm.errorMessage == nil)
        #expect(vm.generatedValue.count == 22)
        #expect(vm.assessment != nil)
        #expect(!vm.generatedValue.contains("0"))
        #expect(!vm.generatedValue.contains("O"))

        vm.copy(using: harness.store)
        #expect(harness.pasteboard.string == vm.generatedValue)

        vm.mode = .passphrase
        vm.wordCount = 5
        vm.separator = "."
        vm.capitalize = true
        vm.includeNumber = true
        vm.regenerate()

        #expect(vm.errorMessage == nil)
        #expect(vm.generatedValue.split(separator: ".").count == 5)
    }

    @Test
    @MainActor
    func watchtowerDetectsWeakReusedMissing2FaOldAndHttpFindings() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let reusedPassword = "UniqueEnough!Reused#9482"
        harness.engine.storedItems = [
            iOSTestFixtures.login(
                id: "weak-http",
                name: "Legacy Router",
                username: "admin",
                password: "password",
                totp: nil,
                uri: "http://router.example.com/login",
                passwordRevisionDate: "2024-01-01T00:00:00Z"
            ),
            iOSTestFixtures.login(
                id: "reuse-a",
                name: "Forum A",
                username: "alice",
                password: reusedPassword,
                totp: "JBSWY3DPEHPK3PXP",
                uri: "https://foruma.example.com"
            ),
            iOSTestFixtures.login(
                id: "reuse-b",
                name: "Forum B",
                username: "alice",
                password: reusedPassword,
                totp: nil,
                uri: "https://forumb.example.com"
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let referenceDate = Date(timeIntervalSince1970: 1_796_400_000)
        let summary = WatchtowerAuditSummary.build(
            from: harness.store.items,
            report: harness.store.watchtowerReport,
            now: referenceDate
        )

        #expect(summary.totalLogins == 3)
        #expect(summary.weakPasswords.map(\.itemId) == ["weak-http"])
        #expect(summary.reusedItemCount == 2)
        #expect(Set(summary.missingTwoFactor.map(\.itemId)) == ["weak-http", "reuse-b"])
        #expect(summary.oldPasswords.map(\.itemId) == ["weak-http"])
        #expect(summary.httpFindings.map(\.itemId) == ["weak-http"])
        #expect(summary.totalAffectedItemCount == 3)

        let splitVm = VaultSplitViewModel()
        splitVm.navigateToWatchtowerItem(id: "weak-http", in: harness.store)
        #expect(splitVm.selectedItemId == "weak-http")
    }

    @Test
    @MainActor
    func watchtowerSummaryCarriesExpiringCredentialsInReportOrder() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        func apiCredential(id: String, name: String, expiry: String?) -> FfiVaultItem {
            var fields = [FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil)]
            if let expiry {
                fields.append(FfiVaultField(name: "Expires", fieldType: .text, value: expiry, linkedId: nil))
            }
            return iOSTestFixtures.login(
                id: id,
                name: name,
                totp: "JBSWY3DPEHPK3PXP",
                uri: "https://\(id).example.com",
                fields: fields
            )
        }

        harness.engine.storedItems = [
            apiCredential(id: "later", name: "Later Token", expiry: "2000-03-01"),
            apiCredential(id: "sooner", name: "Sooner Token", expiry: "2000-01-01"),
            apiCredential(id: "far", name: "Far Token", expiry: "2999-01-01"),
            apiCredential(id: "none", name: "No Expiry Token", expiry: nil),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let summary = WatchtowerAuditSummary.build(
            from: harness.store.items,
            report: harness.store.watchtowerReport
        )
        #expect(summary.expiringCredentials.map(\.item.itemId) == ["sooner", "later"])
        #expect(summary.expiringCredentials.map(\.expiry) == ["2000-01-01", "2000-03-01"])
        #expect(summary.expiringCredentials.map(\.item.itemName) == ["Sooner Token", "Later Token"])
        #expect(summary.totalAffectedItemCount >= 2)
    }

    @Test
    @MainActor
    func watchtowerSummaryHasNoExpiringCredentialsForPlainLogins() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedItems = [
            iOSTestFixtures.login(id: "plain", name: "Plain", totp: "JBSWY3DPEHPK3PXP", uri: "https://plain.example.com"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let summary = WatchtowerAuditSummary.build(
            from: harness.store.items,
            report: harness.store.watchtowerReport
        )
        #expect(summary.expiringCredentials.isEmpty)
    }
}
