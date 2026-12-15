import Foundation
import LocalAuthentication
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSRepromptBiometricActionTests {
    private static let masterPassword = "MasterPassword!2026"

    @MainActor
    private static func waitUntil(
        _ condition: @MainActor () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Condition not met within 10 seconds", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func repromptBank() -> FfiVaultItem {
        var bank = iOSTestFixtures.login(
            id: "bank",
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123",
            totp: "GEZDGNBVGY3TQOJQ",
            notes: "bank-recovery-codes"
        )
        bank.reprompt = 1
        return bank
    }

    @MainActor
    private static func signedIn(
        storesBiometricKey: Bool = true
    ) async throws -> (iOSTestStoreHarness, VaultSplitViewModel, FfiVaultItem) {
        let harness = iOSTestStoreHarness.make()
        harness.engine.storedItems = [repromptBank()]
        if !storesBiometricKey {
            harness.engine.storedUserKey = Data()
        }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: masterPassword
        )
        if storesBiometricKey {
            try await waitUntil { harness.store.canVerifyWithBiometrics }
            #expect(harness.store.canVerifyWithBiometrics)
        }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        let bank = try #require(harness.store.items.first(where: { $0.id == "bank" }))
        return (harness, viewModel, bank)
    }

    @MainActor
    private static func expectHidden(_ item: FfiVaultItem, viewModel: VaultSplitViewModel, harness: iOSTestStoreHarness) {
        let store = harness.store
        #expect(!viewModel.isRevealed(item, store: store))
        #expect(viewModel.revealedItem(item, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: item, store: store))
        #expect(harness.pasteboard.string == nil)
        #expect(!viewModel.canEdit(item, store: store))
    }

    @MainActor
    private static func action(
        _ harness: iOSTestStoreHarness,
        _ viewModel: VaultSplitViewModel,
        _ item: FfiVaultItem,
        biometryType: LABiometryType = .faceID
    ) -> iOSRepromptBiometricAction {
        iOSRepromptBiometricAction(
            store: harness.store,
            splitViewModel: viewModel,
            item: item,
            biometryType: biometryType
        )
    }

    @Test
    @MainActor
    func theOfferNamesTheDevicesBiometryAndIsAbsentWithoutBiometry() async throws {
        let (harness, viewModel, bank) = try await Self.signedIn()
        defer { harness.cleanup() }

        #expect(
            Self.action(harness, viewModel, bank, biometryType: .faceID).offer
                == iOSRepromptBiometricAction.Offer(title: "Use Face ID", systemImage: "faceid")
        )
        #expect(
            Self.action(harness, viewModel, bank, biometryType: .touchID).offer
                == iOSRepromptBiometricAction.Offer(title: "Use Touch ID", systemImage: "touchid")
        )
        #expect(Self.action(harness, viewModel, bank, biometryType: .none).offer == nil)
        #expect(Self.action(harness, viewModel, bank, biometryType: .opticID).offer == nil)
    }

    @Test
    @MainActor
    func nothingIsOfferedWhenBiometricUnlockIsOff() async throws {
        let (harness, viewModel, bank) = try await Self.signedIn()
        defer { harness.cleanup() }
        harness.store.isBiometricUnlockEnabled = false
        #expect(!harness.store.canVerifyWithBiometrics)

        #expect(Self.action(harness, viewModel, bank, biometryType: .faceID).offer == nil)
        #expect(Self.action(harness, viewModel, bank, biometryType: .touchID).offer == nil)
    }

    @Test
    @MainActor
    func nothingIsOfferedOrReadWithoutAStoredKey() async throws {
        let (harness, viewModel, bank) = try await Self.signedIn(storesBiometricKey: false)
        defer { harness.cleanup() }
        #expect(harness.store.status == .unlocked)
        #expect(harness.store.isBiometricUnlockEnabled)
        #expect(!harness.store.hasBiometricKeyStored)
        #expect(!harness.store.canVerifyWithBiometrics)
        let action = Self.action(harness, viewModel, bank, biometryType: .faceID)

        #expect(action.offer == nil)
        #expect(!(await action.run()))
        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)
        #expect(viewModel.repromptErrorMessage == nil)
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func aSuccessfulFaceIDCheckRevealsTheItemThroughTheBiometryOnlyLookup() async throws {
        let (harness, viewModel, bank) = try await Self.signedIn()
        defer { harness.cleanup() }
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)
        let authenticatedReadsBefore = harness.keychainBackend.authenticatedReadReasons
        let gateCallsBefore = harness.biometrics.callCount

        #expect(await Self.action(harness, viewModel, bank).run())

        #expect(harness.keychainBackend.biometryOnlyReadReasons == ["Show this item"])
        #expect(harness.keychainBackend.authenticatedReadReasons == authenticatedReadsBefore)
        #expect(harness.biometrics.callCount == gateCallsBefore + 1)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
        #expect(viewModel.repromptErrorMessage == nil)
        #expect(!viewModel.isVerifyingReprompt)
        let revealed = try #require(viewModel.revealedItem(bank, store: harness.store))
        #expect(revealed.login?.password == "bank-password-123")
        #expect(revealed.notes == "bank-recovery-codes")
        #expect(viewModel.copySecret("bank-password-123", of: bank, store: harness.store))
        #expect(harness.pasteboard.string == "bank-password-123")
        #expect(harness.store.status == .unlocked)
    }

    @Test(arguments: [BiometricAuthError.cancelled, BiometricAuthError.userFallback])
    @MainActor
    func anAbandonedCheckKeepsTheItemHiddenWithoutAnError(_ error: BiometricAuthError) async throws {
        let (harness, viewModel, bank) = try await Self.signedIn()
        defer { harness.cleanup() }
        harness.keychainBackend.authenticationGate = { throw error }

        #expect(!(await Self.action(harness, viewModel, bank).run()))

        #expect(harness.keychainBackend.biometryOnlyReadReasons == ["Show this item"])
        #expect(viewModel.repromptErrorMessage == nil)
        #expect(!viewModel.isVerifyingReprompt)
        #expect(viewModel.selectedItemId == "bank")
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func withBiometricUnlockOffTheActionRevealsNothingAndReadsNoKey() async throws {
        let (harness, viewModel, bank) = try await Self.signedIn()
        defer { harness.cleanup() }
        harness.store.isBiometricUnlockEnabled = false
        let authenticatedReadsBefore = harness.keychainBackend.authenticatedReadReasons
        let gateCallsBefore = harness.biometrics.callCount

        #expect(!(await Self.action(harness, viewModel, bank).run()))

        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)
        #expect(harness.keychainBackend.authenticatedReadReasons == authenticatedReadsBefore)
        #expect(harness.biometrics.callCount == gateCallsBefore)
        #expect(viewModel.repromptErrorMessage == nil)
        #expect(harness.store.status == .unlocked)
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)
    }
}
