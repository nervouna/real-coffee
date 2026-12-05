import AppKit
import Foundation
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@Suite
struct QuickAccessViewModelTests {
    @Test
    @MainActor
    func lockedVaultAutoTriggersTouchIdAndFocusesSearchOnUnlock() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "github", name: "GitHub", username: "octocat", password: "gh-secret-password"),
            TestFixtures.login(id: "aws", name: "AWS Console", username: "admin", password: "aws-secret-password"),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: harness.store)

        #expect(vm.biometricUnlockAttemptCount == 1)
        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .unlocked)
        #expect(vm.searchFocusRequestToken == 1)
        #expect(vm.searchResults(in: harness.store).count == 2)
        #expect(vm.selectedItemId != nil)
    }

    @Test
    @MainActor
    func failedTouchIdFallsBackToInlineMasterPassword() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "github", name: "GitHub"),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        harness.biometrics.nextResult = .failure(.cancelled)

        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: harness.store)

        #expect(harness.store.status == .locked)
        #expect(vm.passwordFocusRequestToken == 1)
        #expect(vm.errorMessage == nil)

        vm.unlockPassword = "wrong-password"
        await vm.unlockWithPassword(store: harness.store)
        #expect(harness.store.status == .locked)
        #expect(vm.errorMessage != nil)

        vm.unlockPassword = "MasterPassword!2026"
        await vm.unlockWithPassword(store: harness.store)
        #expect(harness.store.status == .unlocked)
        #expect(vm.unlockPassword.isEmpty)
        #expect(vm.searchFocusRequestToken == 1)
        #expect(vm.selectedItemId == "github")
    }

    @Test
    @MainActor
    func searchArrowNavigationAndPrimaryCopyWithDismiss() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "alpha", name: "Alpha Service", username: "alpha-user", password: "alpha-password"),
            TestFixtures.login(id: "beta", name: "Beta Portal", username: "beta-user", password: "beta-password"),
            TestFixtures.secureNote(
                id: "openai-key",
                name: "OpenAI Production",
                notes: "API key for prod",
                fields: [
                    FfiVaultField(name: "Key ID", fieldType: .text, value: "key_prod_01", linkedId: nil),
                    FfiVaultField(name: "Secret", fieldType: .hidden, value: "sk-live-secret-999", linkedId: nil),
                ]
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = QuickAccessViewModel()
        var dismissCount = 0
        vm.onDismiss = {
            dismissCount += 1
        }

        await vm.prepareForPresentation(store: harness.store)
        let initialOrder = vm.searchResults(in: harness.store).map(\.id)
        #expect(initialOrder.count == 3)
        #expect(vm.selectedItemId == initialOrder.first)

        vm.moveSelectionDown(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[1])
        vm.moveSelectionDown(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[2])
        vm.moveSelectionDown(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[2])

        vm.moveSelectionUp(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[1])
        vm.moveSelectionUp(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[0])
        vm.moveSelectionUp(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[0])

        vm.updateSearchQuery("beta", in: harness.store)
        #expect(vm.searchResults(in: harness.store).map(\.id) == ["beta"])
        #expect(vm.selectedItemId == "beta")

        let copiedLogin = vm.performPrimaryAction(store: harness.store)
        #expect(copiedLogin)
        #expect(dismissCount == 1)
        #expect(harness.pasteboard.string(forType: .string) == "beta-password")
        #expect(harness.pasteboard.types?.contains(.concealed) == true)

        vm.updateSearchQuery("openai", in: harness.store)
        #expect(vm.selectedItemId == "openai-key")
        let copiedApiKey = vm.performPrimaryAction(store: harness.store)
        #expect(copiedApiKey)
        #expect(dismissCount == 2)
        #expect(harness.pasteboard.string(forType: .string) == "sk-live-secret-999")
    }

    @Test
    @MainActor
    func shortcutDispatchCopiesFieldsOpensMainWindowAndDismissesOnEsc() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(
                id: "totp-login",
                name: "GitHub",
                username: "octocat",
                password: "gh-password-123",
                totp: "GEZDGNBVGY3TQOJQ"
            ),
            TestFixtures.login(
                id: "no-totp-login",
                name: "Plain Site",
                username: "plainuser",
                password: "plain-password",
                totp: nil
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = QuickAccessViewModel()
        var dismissCount = 0
        var openedItemIds: [String] = []
        vm.onDismiss = { dismissCount += 1 }
        vm.onOpenInMainWindow = { openedItemIds.append($0) }

        await vm.prepareForPresentation(store: harness.store)
        vm.updateSearchQuery("github", in: harness.store)
        #expect(vm.selectedItemId == "totp-login")

        #expect(vm.copyUsernameOrLabel(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "octocat")
        #expect(dismissCount == 1)

        #expect(vm.copyPrimarySecret(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        #expect(dismissCount == 2)

        let selected = try #require(vm.selectedItem(in: harness.store))
        let expectedTotp = try #require(try harness.store.totpCode(for: selected, timestampSecs: 59))
        #expect(vm.copyTotp(store: harness.store, timestampSecs: 59))
        #expect(harness.pasteboard.string(forType: .string) == expectedTotp.code)
        #expect(harness.pasteboard.string(forType: .string) == "263420")
        #expect(dismissCount == 3)

        #expect(vm.openSelectedInMainWindow(store: harness.store))
        #expect(openedItemIds == ["totp-login"])
        #expect(dismissCount == 4)

        vm.updateSearchQuery("plain", in: harness.store)
        #expect(vm.selectedItemId == "no-totp-login")
        #expect(!vm.copyTotp(store: harness.store, timestampSecs: 59))
        #expect(dismissCount == 4)
        #expect(vm.toastMessage != nil)

        vm.dismiss()
        #expect(dismissCount == 5)
        #expect(!vm.isPresented)
    }

    @Test
    @MainActor
    func returnAutoCopiesTotpAfterDelayWhenEnabled() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(
                id: "totp-login",
                name: "GitHub",
                username: "octocat",
                password: "gh-password-123",
                totp: "JBSWY3DPEHPK3PXP"
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.autoCopyTotp = true

        let vm = QuickAccessViewModel()
        vm.totpAutoCopyDelaySeconds = 0.05
        vm.onDismiss = { [weak vm] in vm?.handleDidDismiss() }
        await vm.prepareForPresentation(store: harness.store)

        #expect(vm.performPrimaryAction(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        vm.handleDidDismiss()

        try await Task.sleep(for: .milliseconds(150))
        let copiedAfterDelay = harness.pasteboard.string(forType: .string)
        #expect(copiedAfterDelay != nil)
        #expect(copiedAfterDelay != "gh-password-123")
        #expect(copiedAfterDelay?.count == 6)
    }

    @Test
    @MainActor
    func repromptItemNeedsTheMasterPasswordBeforeEveryCopy() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        var bank = TestFixtures.login(
            id: "bank",
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123",
            totp: "GEZDGNBVGY3TQOJQ"
        )
        bank.reprompt = 1
        harness.engine.storedItems = [bank]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.autoCopyTotp = false

        let vm = QuickAccessViewModel()
        var dismissCount = 0
        vm.onDismiss = { dismissCount += 1 }
        await vm.prepareForPresentation(store: harness.store)
        #expect(vm.selectedItemId == "bank")
        let focusToken = vm.passwordFocusRequestToken

        #expect(!vm.performPrimaryAction(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt == QuickAccessRepromptRequest(itemId: "bank", itemName: "Bank", action: .primary))
        #expect(vm.passwordFocusRequestToken == focusToken + 1)
        #expect(dismissCount == 0)

        vm.repromptPassword = "wrong-password"
        let wrongAccepted = await vm.submitRepromptPassword(store: harness.store)
        #expect(!wrongAccepted)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.errorMessage != nil)
        #expect(vm.pendingReprompt?.action == .primary)
        #expect(harness.store.status == .unlocked)

        vm.repromptPassword = "MasterPassword!2026"
        let primaryCopied = await vm.submitRepromptPassword(store: harness.store)
        #expect(primaryCopied)
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")
        #expect(vm.pendingReprompt == nil)
        #expect(vm.repromptPassword.isEmpty)
        #expect(dismissCount == 1)

        harness.pasteboard.clearContents()
        await vm.prepareForPresentation(store: harness.store)
        #expect(!vm.copyPrimarySecret(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt?.action == .secret)
        vm.repromptPassword = "MasterPassword!2026"
        let secretCopied = await vm.submitRepromptPassword(store: harness.store)
        #expect(secretCopied)
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")

        harness.pasteboard.clearContents()
        await vm.prepareForPresentation(store: harness.store)
        #expect(!vm.copyTotp(store: harness.store, timestampSecs: 59))
        #expect(vm.pendingReprompt?.action == .totp(timestampSecs: 59))
        vm.dismiss()
        #expect(vm.pendingReprompt == nil)
        vm.repromptPassword = "MasterPassword!2026"
        let copiedAfterDismissal = await vm.submitRepromptPassword(store: harness.store)
        #expect(!copiedAfterDismissal)
        #expect(harness.pasteboard.string(forType: .string) == nil)

        await vm.prepareForPresentation(store: harness.store)
        #expect(!vm.copyTotp(store: harness.store, timestampSecs: 59))
        vm.repromptPassword = "MasterPassword!2026"
        let totpCopied = await vm.submitRepromptPassword(store: harness.store)
        #expect(totpCopied)
        #expect(harness.pasteboard.string(forType: .string) == "263420")

        await vm.prepareForPresentation(store: harness.store)
        #expect(vm.copyUsernameOrLabel(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "bank-user")
        #expect(harness.engine.verifyMasterPasswordCallCount == 4)
    }

    @MainActor
    private static func presentRepromptLogin() async throws -> (TestStoreHarness, QuickAccessViewModel) {
        let harness = TestStoreHarness.make()
        var bank = TestFixtures.login(id: "bank", name: "Bank", username: "bank-user", password: "bank-password-123")
        bank.reprompt = 1
        harness.engine.storedItems = [
            bank,
            TestFixtures.login(id: "github", name: "GitHub", username: "octocat", password: "gh-password-123"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: harness.store)
        return (harness, vm)
    }

    @Test
    @MainActor
    func theSearchQueryRejectsEditsWhileARepromptIsPending() async throws {
        let (harness, vm) = try await Self.presentRepromptLogin()
        defer { harness.cleanup() }

        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.performPrimaryAction(store: harness.store))
        #expect(vm.pendingReprompt?.itemId == "bank")
        vm.updateSearchQuery("MasterPassword!2026", in: harness.store)
        #expect(vm.searchQuery == "bank")
        #expect(vm.selectedItemId == "bank")

        vm.repromptPassword = "MasterPassword!2026"
        #expect(await vm.submitRepromptPassword(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")
        vm.updateSearchQuery("git", in: harness.store)
        #expect(vm.searchQuery == "git")
        #expect(vm.selectedItemId == "github")

        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.copyPrimarySecret(store: harness.store))
        vm.updateSearchQuery("MasterPassword!2026", in: harness.store)
        #expect(vm.searchQuery == "bank")
        vm.dismiss()
        vm.updateSearchQuery("git", in: harness.store)
        #expect(vm.searchQuery == "git")

        await vm.prepareForPresentation(store: harness.store)
        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.copyPrimarySecret(store: harness.store))
        await vm.prepareForPresentation(store: harness.store)
        vm.updateSearchQuery("git", in: harness.store)
        #expect(vm.searchQuery == "git")
        #expect(vm.pendingReprompt == nil)
    }

    @Test
    @MainActor
    func aPendingRepromptLeavesNoPlainTextFieldInThePanel() async throws {
        let (harness, vm) = try await Self.presentRepromptLogin()
        defer { harness.cleanup() }
        let hostingView = NSHostingView(rootView: QuickAccessView(store: harness.store, viewModel: vm))
        let window = QuickAccessPanel(
            contentRect: NSRect(origin: .zero, size: QuickAccessPanelController.defaultPanelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        QuickAccessFocusProbe.window = window
        QuickAccessFocusProbe.log("test window created")
        window.contentView = hostingView
        QuickAccessFocusProbe.log("test contentView set")
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        QuickAccessFocusProbe.log("test made key active=\(NSApp.isActive)")

        let beforePrompt = try await Self.renderedTextFields(in: hostingView)
        Self.probeFields("beforePrompt", beforePrompt)
        #expect(beforePrompt.count == 1)
        #expect(beforePrompt.allSatisfy { !($0 is NSSecureTextField) })
        await Self.waitForFocus(in: window, on: beforePrompt.first)
        QuickAccessFocusProbe.log("test beforePrompt wait done match=\(Self.focusedTextField(in: window) === beforePrompt.first)")
        #expect(Self.focusedTextField(in: window) === beforePrompt.first)

        QuickAccessFocusProbe.log("test performPrimaryAction begin")
        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.performPrimaryAction(store: harness.store))
        QuickAccessFocusProbe.log("test performPrimaryAction end")
        let whilePending = try await Self.renderedTextFields(in: hostingView)
        Self.probeFields("whilePending", whilePending)
        #expect(whilePending.count == 1)
        #expect(whilePending.allSatisfy { $0 is NSSecureTextField })
        await Self.waitForFocus(in: window, on: whilePending.first)
        QuickAccessFocusProbe.log("test whilePending wait done match=\(Self.focusedTextField(in: window) === whilePending.first)")
        #expect(Self.focusedTextField(in: window) === whilePending.first)

        QuickAccessFocusProbe.log("test dismiss begin")
        vm.dismiss()
        QuickAccessFocusProbe.log("test dismiss end")
        let afterDismissal = try await Self.renderedTextFields(in: hostingView)
        Self.probeFields("afterDismissal", afterDismissal)
        #expect(afterDismissal.count == 1)
        #expect(afterDismissal.allSatisfy { !($0 is NSSecureTextField) })
        await Self.waitForFocus(in: window, on: afterDismissal.first)
        QuickAccessFocusProbe.log("test afterDismissal wait done match=\(Self.focusedTextField(in: window) === afterDismissal.first)")
        #expect(Self.focusedTextField(in: window) === afterDismissal.first)

        if Self.focusedTextField(in: window) !== afterDismissal.first {
            QuickAccessFocusProbe.log("test experiment1 bump searchFocusRequestToken")
            vm.searchFocusRequestToken &+= 1
            await Self.waitForFocus(in: window, on: afterDismissal.first)
            QuickAccessFocusProbe.log("test experiment1 done match=\(Self.focusedTextField(in: window) === afterDismissal.first)")
        }
        if Self.focusedTextField(in: window) !== afterDismissal.first {
            let accepted = window.makeFirstResponder(afterDismissal.first)
            QuickAccessFocusProbe.log("test experiment2 makeFirstResponder accepted=\(accepted)")
            try await Task.sleep(for: .milliseconds(300))
            QuickAccessFocusProbe.log("test experiment2 done match=\(Self.focusedTextField(in: window) === afterDismissal.first)")
        }
        QuickAccessFocusProbe.log("test end")
        QuickAccessFocusProbe.window = nil
        withExtendedLifetime(window) {}
    }

    @MainActor
    private static func probeFields(_ label: String, _ fields: [NSTextField]) {
        let names = fields.map { QuickAccessFocusProbe.describe($0) }.joined(separator: ",")
        QuickAccessFocusProbe.log("test \(label) fields=[\(names)] active=\(NSApp.isActive)")
    }

    @MainActor
    private static func focusedTextField(in window: NSWindow) -> NSTextField? {
        if let editor = window.firstResponder as? NSText {
            return editor.delegate as? NSTextField
        }
        return window.firstResponder as? NSTextField
    }

    @MainActor
    private static func waitForFocus(in window: NSWindow, on field: NSTextField?) async {
        let deadline = ContinuousClock.now + .seconds(2)
        var last = QuickAccessFocusProbe.describe(window.firstResponder)
        QuickAccessFocusProbe.log("test wait start target=\(QuickAccessFocusProbe.describe(field))")
        while focusedTextField(in: window) !== field, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            let now = QuickAccessFocusProbe.describe(window.firstResponder)
            if now != last {
                QuickAccessFocusProbe.log("test wait responder changed")
                last = now
            }
        }
    }

    @MainActor
    private static func renderedTextFields(in hostingView: NSView) async throws -> [NSTextField] {
        try await Task.sleep(for: .milliseconds(100))
        hostingView.layoutSubtreeIfNeeded()
        var found: [NSTextField] = []
        var pending: [NSView] = [hostingView]
        while let view = pending.popLast() {
            if let field = view as? NSTextField, field.isEditable {
                found.append(field)
            }
            pending.append(contentsOf: view.subviews)
        }
        return found
    }

    @MainActor
    private static func presentTotpLogin() async throws -> (TestStoreHarness, QuickAccessViewModel) {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = [
            TestFixtures.login(
                id: "totp-login",
                name: "GitHub",
                username: "octocat",
                password: "gh-password-123",
                totp: "JBSWY3DPEHPK3PXP"
            ),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.autoCopyTotp = true

        let vm = QuickAccessViewModel()
        vm.totpAutoCopyDelaySeconds = 0.3
        vm.onDismiss = { [weak vm] in vm?.handleDidDismiss() }
        await vm.prepareForPresentation(store: harness.store)
        #expect(vm.performPrimaryAction(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        vm.handleDidDismiss()
        return (harness, vm)
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverRunsAfterALockEvenWhenTheVaultIsUnlockedAgain() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        try await harness.store.lock()
        try await harness.store.unlockWithPassword("MasterPassword!2026")
        #expect(harness.store.status == .unlocked)

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        withExtendedLifetime(vm) {}
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverRunsAfterSignOut() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        try await harness.store.signOut()
        let afterSignOut = harness.pasteboard.string(forType: .string)

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == afterSignOut)
        withExtendedLifetime(vm) {}
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverRunsAfterThePanelIsDismissed() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        await vm.prepareForPresentation(store: harness.store)
        vm.dismiss()

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverClobbersANewerPasteboardValue() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        harness.pasteboard.clearContents()
        harness.pasteboard.setString("copied-by-the-user", forType: .string)

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == "copied-by-the-user")
        withExtendedLifetime(vm) {}
    }
}
