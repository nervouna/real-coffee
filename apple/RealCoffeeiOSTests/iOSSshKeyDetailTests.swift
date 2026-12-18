import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSSshKeyDetailTests {
    private static let masterPassword = "MasterPassword!2026"
    private static let privateKey = "-----BEGIN OPENSSH PRIVATE KEY-----\nsecret-material\n-----END OPENSSH PRIVATE KEY-----"
    private static let publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakePublicKey"
    private static let fingerprint = "SHA256:fakeFingerprint"

    @MainActor
    private static func harness(reprompt: Bool) async throws -> (iOSTestStoreHarness, VaultSplitViewModel, FfiVaultItem) {
        let harness = iOSTestStoreHarness.make()
        var ssh = iOSTestFixtures.sshKey(id: "ssh", name: "Deploy Key")
        if reprompt {
            ssh.reprompt = 1
        }
        harness.engine.storedItems = [ssh]
        harness.engine.storedSshPrivateKeys = ["ssh": privateKey]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: masterPassword
        )
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "ssh")
        let item = try #require(harness.store.items.first(where: { $0.id == "ssh" }))
        return (harness, viewModel, item)
    }

    @Test
    @MainActor
    func thePublicKeyAndFingerprintCopyActionsCopyTheItemValues() async throws {
        let (harness, viewModel, item) = try await Self.harness(reprompt: false)
        defer { harness.cleanup() }
        let banner = ClipboardBannerController()
        let actions = iOSSshKeyActions(
            store: harness.store,
            splitViewModel: viewModel,
            clipboardBanner: banner,
            item: item
        )

        actions.copyPublicKey()
        #expect(harness.pasteboard.string == Self.publicKey)
        #expect(banner.copiedLabel == "Public Key")

        actions.copyFingerprint()
        #expect(harness.pasteboard.string == Self.fingerprint)
        #expect(banner.copiedLabel == "Fingerprint")
    }

    @Test
    @MainActor
    func thePrivateKeyIsHiddenUntilRevealedThenCopiesThroughTheBanner() async throws {
        let (harness, viewModel, item) = try await Self.harness(reprompt: false)
        defer { harness.cleanup() }
        let banner = ClipboardBannerController()
        let actions = iOSSshKeyActions(
            store: harness.store,
            splitViewModel: viewModel,
            clipboardBanner: banner,
            item: item
        )

        #expect(actions.revealedPrivateKey == nil)
        actions.copyPrivateKey()
        #expect(harness.pasteboard.string == nil)

        #expect(await actions.revealPrivateKey())
        #expect(actions.revealedPrivateKey == Self.privateKey)
        actions.copyPrivateKey()
        #expect(harness.pasteboard.string == Self.privateKey)
        #expect(banner.copiedLabel == "Private Key")

        actions.hidePrivateKey()
        #expect(actions.revealedPrivateKey == nil)
    }

    @Test
    @MainActor
    func tappingAHiddenPrivateKeyCopiesItWithoutRevealingIt() async throws {
        let (harness, viewModel, item) = try await Self.harness(reprompt: false)
        defer { harness.cleanup() }
        let banner = ClipboardBannerController()
        let actions = iOSSshKeyActions(
            store: harness.store,
            splitViewModel: viewModel,
            clipboardBanner: banner,
            item: item
        )

        await actions.copyPrivateKeyWithoutRevealing()
        #expect(harness.pasteboard.string == Self.privateKey)
        #expect(banner.copiedLabel == "Private Key")
        #expect(actions.revealedPrivateKey == nil)
    }

    @Test
    @MainActor
    func tappingAHiddenPrivateKeyBehindAnUnansweredRepromptCopiesNothing() async throws {
        let (harness, viewModel, item) = try await Self.harness(reprompt: true)
        defer { harness.cleanup() }
        let banner = ClipboardBannerController()
        let actions = iOSSshKeyActions(
            store: harness.store,
            splitViewModel: viewModel,
            clipboardBanner: banner,
            item: item
        )

        await actions.copyPrivateKeyWithoutRevealing()
        #expect(harness.pasteboard.string == nil)
        #expect(!banner.isVisible)
    }

    @Test
    @MainActor
    func aRepromptItemExposesNoSshValueUntilTheRepromptSucceeds() async throws {
        let (harness, viewModel, item) = try await Self.harness(reprompt: true)
        defer { harness.cleanup() }
        let banner = ClipboardBannerController()
        let actions = iOSSshKeyActions(
            store: harness.store,
            splitViewModel: viewModel,
            clipboardBanner: banner,
            item: item
        )

        #expect(!(await actions.revealPrivateKey()))
        #expect(actions.revealedPrivateKey == nil)
        actions.copyPrivateKey()
        actions.copyPublicKey()
        actions.copyFingerprint()
        #expect(harness.pasteboard.string == nil)
        #expect(!banner.isVisible)

        viewModel.repromptPassword = "wrong-password"
        #expect(!(await viewModel.submitRepromptPassword(for: item, store: harness.store)))
        #expect(!(await actions.revealPrivateKey()))
        #expect(actions.revealedPrivateKey == nil)
        #expect(harness.pasteboard.string == nil)

        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: item, store: harness.store))
        #expect(actions.revealedPrivateKey == nil)
        #expect(await actions.revealPrivateKey())
        #expect(actions.revealedPrivateKey == Self.privateKey)
        actions.copyPublicKey()
        #expect(harness.pasteboard.string == Self.publicKey)
    }

    @Test
    @MainActor
    func leavingTheItemHidesARevealedPrivateKeyAgain() async throws {
        let (harness, viewModel, item) = try await Self.harness(reprompt: true)
        defer { harness.cleanup() }
        let actions = iOSSshKeyActions(
            store: harness.store,
            splitViewModel: viewModel,
            clipboardBanner: ClipboardBannerController(),
            item: item
        )
        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: item, store: harness.store))
        #expect(await actions.revealPrivateKey())

        viewModel.closeItemDetail(id: "ssh")
        #expect(actions.revealedPrivateKey == nil)
        viewModel.openItemDetail(id: "ssh")
        #expect(actions.revealedPrivateKey == nil)
    }
}
