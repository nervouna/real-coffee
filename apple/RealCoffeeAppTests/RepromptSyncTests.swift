import AppKit
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct RepromptSyncTests {
    enum Interruption: CaseIterable, Sendable {
        case secret, favorite, removal, selection, lock, signOut, storeSwitch
    }

    private func signedIn() async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        var item = TestFixtures.login(
            id: "one",
            name: "First",
            password: "é",
            totp: String(repeating: "A", count: 16)
        )
        item.reprompt = 1
        harness.engine.storedItems = [item, TestFixtures.login(id: "other", name: "Second")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "test@example.invalid",
            masterPassword: UUID().uuidString
        )
        return harness
    }

    private func holdVerification(_ harness: TestStoreHarness, biometric: Bool) async throws -> TrashMoveGate {
        let gate = TrashMoveGate()
        if biometric {
            let deadline = ContinuousClock.now + .seconds(10)
            while !harness.store.canVerifyWithBiometrics {
                guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(10))
            }
            harness.keychainBackend.authenticationGate = { gate.pass() }
        } else {
            harness.engine.repromptGate = gate
        }
        return gate
    }

    private func verify(
        _ harness: TestStoreHarness,
        model: VaultSplitViewModel,
        biometric: Bool = false
    ) async throws -> Bool {
        let selected = harness.store.items.first { $0.id == "one" }
        let item = try #require(selected)
        if biometric {
            return await model.submitRepromptBiometrics(for: item, store: harness.store)
        }
        model.repromptPassword = harness.engine.expectedMasterPassword
        return await model.submitRepromptPassword(for: item, store: harness.store)
    }

    @Test(arguments: [false, true])
    func verificationSurvivesOnlyProvenHarmlessChanges(_ biometric: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "one"
        let gate = try await holdVerification(harness, biometric: biometric)
        defer { gate.open() }
        let task = Task { try await verify(harness, model: model, biometric: biometric) }
        try await gate.waitUntilEntered()
        harness.engine.storedItems[1].name = "Different"
        _ = try await store.sync()
        gate.open()
        let approved = try await task.value
        #expect(approved)
        let item = try #require(store.items.first)
        let oldTarget = try #require(model.detailTarget(for: item.id, store: store))
        let field = model.largeTypeField(id: "password", of: item)
        let password = try #require(field)
        model.showInLargeType(password, of: item, store: store)
        let presented = model.presentedLargeType(store: store) != nil
        #expect(presented)
        for time in [UInt64(59), UInt64(60)] {
            let available = model.totpCode(for: item, store: store, timestampSecs: time) != nil
            #expect(available)
        }
        harness.engine.storedItems[1].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        #expect(model.isCurrent(oldTarget, store: store))
        let preserved = model.presentedLargeType(store: store) != nil
        #expect(preserved)
        harness.engine.storedItems[0].favorite.toggle()
        harness.engine.storedItems[0].revisionDate = "2026-12-27T00:00:01Z"
        try store.reloadItemsFromSharedStorage()
        #expect(!model.isCurrent(oldTarget, store: store))
        let dismissed = model.presentedLargeType(store: store) == nil
        #expect(dismissed)
        let favorite = try #require(store.items.first)
        let stillApproved = model.isRevealed(favorite, store: store)
        #expect(stillApproved)
        let copied = model.copySecret("sample", of: item, store: store)
        #expect(!copied)
        harness.engine.storedItems[0].folderId = "folder"
        try store.reloadItemsFromSharedStorage()
        let moved = try #require(store.items.first)
        let approvedAfterMove = model.isRevealed(moved, store: store)
        #expect(approvedAfterMove)
        harness.engine.storedItems[0].favorite.toggle()
        harness.engine.storedItems[0].login?.password = "e\u{301}"
        try store.reloadItemsFromSharedStorage()
        let changed = try #require(store.items.first)
        let revealed = model.isRevealed(changed, store: store)
        let editable = model.canEdit(changed, store: store)
        let copiedCode = model.copyTotp(of: changed, store: store, timestampSecs: 59)
        #expect(!revealed)
        #expect(!editable)
        #expect(!copiedCode)
        let empty = harness.pasteboard.string(forType: .string) == nil
        #expect(empty)
        harness.engine.storedItems[0] = moved
        try store.reloadItemsFromSharedStorage()
        let revived = model.isRevealed(moved, store: store)
        #expect(!revived)
        let reapproved = try await verify(harness, model: model, biometric: biometric)
        #expect(reapproved)
        let available = model.isRevealed(moved, store: store)
        #expect(available)
    }

    @Test(arguments: [false, true], Interruption.allCases)
    func anInterruptedPromptCannotApproveAnotherTarget(_ biometric: Bool, interruption: Interruption) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "one"
        let item = try #require(store.items.first)
        let gate = try await holdVerification(harness, biometric: biometric)
        defer { gate.open() }
        let task = Task { try await verify(harness, model: model, biometric: biometric) }
        try await gate.waitUntilEntered()
        switch interruption {
        case .secret:
            harness.engine.storedItems[0].login?.totp = nil
            _ = try await store.sync()
        case .favorite:
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        case .removal:
            harness.engine.storedItems.removeFirst()
            try store.reloadItemsFromSharedStorage()
            harness.engine.storedItems.insert(item, at: 0)
            try store.reloadItemsFromSharedStorage()
        case .selection:
            model.selectedItemId = "other"
            model.selectedItemId = item.id
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .signOut:
            try await store.signOut()
        case .storeSwitch:
            let second = try await signedIn()
            defer { second.cleanup() }
            #expect(store.sessionEpoch == second.store.sessionEpoch)
            let alternate = try #require(second.store.items.first)
            let transferred = model.isRevealed(alternate, store: second.store)
            #expect(!transferred)
        }
        gate.open()
        let approved = try await task.value
        #expect(!approved)
        let originalVisible = model.isRevealed(item, store: store)
        #expect(!originalVisible)
        #expect(!model.isVerifyingReprompt)
        if case .signOut = interruption {
            #expect(store.status == .signedOut)
            return
        }
        #expect(store.status == .unlocked)
        let current = try #require(store.items.first)
        let hidden = !model.isRevealed(current, store: store)
        #expect(hidden)
        let fresh = try await verify(harness, model: model, biometric: biometric)
        #expect(fresh)
    }

    @Test
    func switchingStoresDoesNotTransferOrReviveApproval() async throws {
        let first = try await signedIn()
        defer { first.cleanup() }
        let second = try await signedIn()
        defer { second.cleanup() }
        let model = VaultSplitViewModel()
        model.selectedItemId = "one"
        let original = try #require(first.store.items.first)
        let approved = try await verify(first, model: model)
        #expect(approved)
        let revealed = model.isRevealed(original, store: first.store)
        let transferred = model.isRevealed(original, store: second.store)
        let revived = model.isRevealed(original, store: first.store)
        #expect(revealed)
        #expect(!transferred)
        #expect(!revived)
    }

    @Test(arguments: [false, true])
    func aSessionTransitionCannotAuthorizeOldDataAgainstANewEpoch(_ bootstrap: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "one"
        let original = try #require(store.items.first)
        let first = try await verify(harness, model: model)
        #expect(first)
        let target = try #require(model.detailTarget(for: original.id, store: store))
        let gate = TrashMoveGate()
        defer { gate.open() }
        harness.engine.sessionTransitionGate = gate
        let transition = Task {
            if bootstrap {
                try await store.bootstrap()
            } else {
                _ = try await store.signIn(
                    baseUrl: "https://vault.example",
                    email: "second@example.invalid",
                    masterPassword: UUID().uuidString
                )
            }
        }
        try await gate.waitUntilEntered()
        #expect(!model.isCurrent(target, store: store))
        #expect(store.itemVersion(for: original.id) == nil)
        #expect(store.repromptVersion(for: original.id) == nil)
        let during = try await verify(harness, model: model)
        #expect(!during)
        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
        gate.open()
        try await transition.value
        let hidden = !model.isRevealed(original, store: store)
        #expect(hidden)
        let approved = try await verify(harness, model: model)
        #expect(approved)
    }

    @Test
    func aPeerReplacementBeforeSshCopyExpiresApprovalAndLeavesTheClipboardEmpty() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        var item = TestFixtures.sshKey(id: "ssh", name: "Key")
        item.reprompt = 1
        harness.engine.storedItems = [item]
        let store = harness.store
        try store.reloadItemsFromSharedStorage()
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        model.repromptPassword = harness.engine.expectedMasterPassword
        let first = await model.submitRepromptPassword(for: item, store: store)
        #expect(first)
        harness.engine.storedSshPrivateKeys[item.id] = UUID().uuidString
        harness.engine.peerVersion = 2
        let copied = await model.copySshPrivateKey(of: item, store: store)
        let empty = harness.pasteboard.string(forType: .string) == nil
        let invalidated = !model.isRevealed(item, store: store)
        #expect(!copied)
        #expect(empty)
        #expect(invalidated)
        #expect(harness.engine.sshPrivateKeyCallCount == 0)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let fresh = await model.submitRepromptPassword(for: item, store: store)
        #expect(fresh)
        let visible = await model.revealSshPrivateKey(of: item, store: store)
        #expect(visible)
    }

    @Test
    func anIsolatedEditOfAnotherItemLeavesAnOpenSshDraftUsable() async throws {
        for requiresApproval in [false, true] {
            let harness = try await signedIn()
            defer { harness.cleanup() }
            let store = harness.store
            var ssh = TestFixtures.sshKey(id: "ssh", name: "Key")
            ssh.reprompt = requiresApproval ? 1 : nil
            harness.engine.storedItems[0] = ssh
            try store.reloadItemsFromSharedStorage()
            let model = VaultSplitViewModel()
            model.selectedItemId = ssh.id
            if requiresApproval {
                model.repromptPassword = harness.engine.expectedMasterPassword
                let granted = await model.submitRepromptPassword(for: ssh, store: store)
                #expect(granted)
            }
            let opened = model.beginEditing(ssh, store: store)
            #expect(opened)
            let access = try #require(model.presentedEditorMode?.access)
            let draft = ItemEditorViewModel(editing: ssh)
            draft.name = "Draft"
            var other = harness.engine.storedItems[1]
            other.favorite.toggle()
            _ = try await store.updateItem(other)
            #expect(access.canReadFields)
            #expect(draft.state(for: access, in: store) == .current)
            harness.engine.reportsUnchanged = true
            let refreshed = try await store.refreshIfChanged()
            #expect(!refreshed)
            #expect(access.canReadFields)
            #expect(draft.state(for: access, in: store) == .current)
            harness.engine.peerVersion = 2
            other.favorite.toggle()
            _ = try await store.updateItem(other)
            #expect(!access.isCurrent)
            let expected: DraftState = requiresApproval ? .requiresVerification : .changed
            #expect(draft.state(for: access, in: store) == expected)
            let saved = await draft.saveIfCurrent(access: access, store: store) != nil
            #expect(!saved)
        }
    }

    @Test
    func aDraftSurvivesSyncWithoutAllowingAStaleSaveOrAStaleReveal() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "one"
        let item = try #require(store.items.first)
        let verified = try await verify(harness, model: model)
        #expect(verified)
        let opened = model.beginEditing(item, store: store)
        #expect(opened)
        let access = try #require(model.presentedEditorMode?.access)
        let draft = ItemEditorViewModel(editing: item)
        draft.name = "Draft"
        #expect(draft.state(for: access, in: store) == .current)
        #expect(draft.state(for: nil, in: store) == .expired)
        let creation = ItemEditorViewModel(creating: .login)
        #expect(creation.state(for: nil, in: store) == .current)
        harness.engine.storedItems[1].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        #expect(draft.state(for: access, in: store) == .current)
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        let metadata = draft.state(for: access, in: store)
        #expect(metadata == .changed)
        #expect(metadata.showsDraft)
        #expect(metadata.warning != nil)
        let attempted = await draft.saveIfCurrent(access: access, store: store) != nil
        #expect(!attempted)
        harness.engine.storedItems[0].notes = "Updated"
        try store.reloadItemsFromSharedStorage()
        let locked = draft.state(for: access, in: store)
        #expect(locked == .requiresVerification)
        #expect(!locked.showsDraft)
        let fresh = try await verify(harness, model: model)
        #expect(fresh)
        #expect(draft.state(for: access, in: store) == .changed)
        let saved = await draft.saveIfCurrent(access: access, store: store) != nil
        #expect(!saved)
        let retained = draft.name == "Draft" && store.items.first?.name == "First"
        #expect(retained)
        harness.engine.storedItems.removeFirst()
        try store.reloadItemsFromSharedStorage()
        let missing = draft.state(for: access, in: store)
        #expect(missing == .unavailable)
        #expect(!missing.showsDraft)
        #expect(missing.warning != nil)
        try await store.lock()
        #expect(draft.state(for: access, in: store) == .expired)
        try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        #expect(draft.state(for: access, in: store) == .expired)
    }

    @Test
    func replacedProtectionAndMissingIdentityRequireFreshVerification() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        model.selectedItemId = "one"
        let store = harness.store
        let original = try #require(store.items.first)
        let approved = try await verify(harness, model: model)
        #expect(approved)
        harness.engine.storedItems[0].reprompt = nil
        try store.reloadItemsFromSharedStorage()
        let publicItem = try #require(store.items.first)
        let publicVisible = model.isRevealed(publicItem, store: store)
        #expect(publicVisible)
        harness.engine.storedItems[0] = original
        try store.reloadItemsFromSharedStorage()
        let revived = model.isRevealed(original, store: store)
        let copied = model.copySecret("sample", of: publicItem, store: store)
        #expect(!revived)
        #expect(!copied)
        harness.engine.storedItems.append(original)
        try store.reloadItemsFromSharedStorage()
        let ambiguous = try await verify(harness, model: model)
        #expect(!ambiguous)
        let visible = model.isRevealed(original, store: store)
        #expect(!visible)
        #expect(model.detailTarget(for: original.id, store: store) == nil)
    }

    @Test(arguments: [false, true], Interruption.allCases)
    func quickAccessRepromptRejectsChangesAndNeverReplaysConsent(
        _ biometric: Bool,
        interruption: Interruption
    ) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let vm = QuickAccessViewModel()
        let store = harness.store
        await vm.prepareForPresentation(store: store)
        vm.selectedItemId = "one"
        #expect(!vm.copyPrimarySecret(store: store))
        let gate = try await holdVerification(harness, biometric: biometric)
        defer { gate.open() }
        vm.repromptPassword = harness.engine.expectedMasterPassword
        let verification = Task { @MainActor in
            if biometric {
                return await vm.submitRepromptBiometrics(store: store)
            }
            return await vm.submitRepromptPassword(store: store)
        }
        try await gate.waitUntilEntered()
        switch interruption {
        case .secret:
            harness.engine.storedItems[0].login?.totp = nil
            _ = try await store.sync()
        case .favorite:
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        case .removal:
            let removed = harness.engine.storedItems.removeFirst()
            try store.reloadItemsFromSharedStorage()
            harness.engine.storedItems.insert(removed, at: 0)
            try store.reloadItemsFromSharedStorage()
        case .selection:
            vm.selectedItemId = "other"
            vm.selectedItemId = "one"
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .signOut:
            try await store.signOut()
        case .storeSwitch:
            let second = try await signedIn()
            defer { second.cleanup() }
            #expect(store.sessionEpoch == second.store.sessionEpoch)
            await vm.prepareForPresentation(store: second.store)
            await vm.prepareForPresentation(store: store)
            vm.selectedItemId = "one"
        }
        gate.open()
        let copied = await verification.value
        #expect(!copied)
        #expect(vm.pendingReprompt == nil)
        let empty = harness.pasteboard.string(forType: .string) == nil
        #expect(empty)
        if case .storeSwitch = interruption {
            #expect(vm.isPresented)
            #expect(!vm.hasInvalidatedReprompt)
        } else {
            expectRetiredPrompt(vm, store: store)
        }
        if case .signOut = interruption {
            #expect(store.status == .signedOut)
            return
        }
        #expect(store.status == .unlocked)
        await vm.prepareForPresentation(store: store)
        vm.selectedItemId = "one"
        #expect(!vm.copyPrimarySecret(store: store))
        vm.repromptPassword = harness.engine.expectedMasterPassword
        #expect(await vm.submitRepromptPassword(store: store))
        #expect(vm.pendingReprompt == nil)
        #expect(!vm.copyPrimarySecret(store: store))
        vm.selectedItemId = "other"
        vm.selectedItemId = "one"
        #expect(vm.pendingReprompt == nil)
    }

    private func expectRetiredPrompt(
        _ vm: QuickAccessViewModel,
        store: VaultStore,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(!vm.isPresented, sourceLocation: sourceLocation)
        #expect(vm.hasInvalidatedReprompt, sourceLocation: sourceLocation)
        #expect(vm.repromptPassword.isEmpty, sourceLocation: sourceLocation)
        #expect(vm.inputTarget(.search, in: store) == nil, sourceLocation: sourceLocation)
        #expect(vm.inputTarget(.password, in: store) == nil, sourceLocation: sourceLocation)
        vm.updateSearchQuery(UUID().uuidString, in: store)
        #expect(vm.searchQuery.isEmpty, sourceLocation: sourceLocation)
    }

    @Test(arguments: [false, true])
    func staleSubmissionCannotTurnAQueuedCredentialIntoSearchText(_ biometric: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let vm = QuickAccessViewModel()
        var dismissals = 0
        vm.onDismiss = {
            dismissals += 1
            vm.handleDidDismiss()
        }
        defer { vm.onDismiss = nil }
        await vm.prepareForPresentation(store: store)
        vm.selectedItemId = "one"
        let search = try #require(vm.inputTarget(.search, in: store))
        #expect(!vm.copyPrimarySecret(store: store))
        vm.repromptPassword = harness.engine.expectedMasterPassword
        let password = try #require(vm.inputTarget(.password, in: store))
        let generation = vm.repromptGeneration
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        #expect(!vm.isCurrent(search, store: store))
        #expect(!vm.isCurrent(password, store: store))
        #expect(vm.inputTarget(.search, in: store) == nil)
        let copied: Bool
        if biometric {
            copied = await vm.submitRepromptBiometrics(store: store)
        } else {
            copied = await vm.submitRepromptPassword(store: store)
        }
        #expect(!copied)
        #expect(dismissals == 1)
        expectRetiredPrompt(vm, store: store)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)
        await vm.prepareForPresentation(store: store)
        vm.selectedItemId = "one"
        vm.updateSearchQuery(UUID().uuidString, in: store, from: search)
        #expect(vm.searchQuery.isEmpty)
        #expect(vm.inputTarget(.search, in: store) != nil)
        #expect(!vm.copyPrimarySecret(store: store))
        let fresh = try #require(vm.inputTarget(.password, in: store))
        vm.dismissInvalidatedReprompt(generation: generation)
        #expect(vm.isCurrent(fresh, store: store))
        #expect(dismissals == 1)
    }

    @Test
    func aRowSwitchDuringAPromptDismissesWithoutActingOrRefocusing() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: store)
        vm.selectedItemId = "one"
        #expect(!vm.performPrimaryAction(store: store))
        vm.repromptPassword = UUID().uuidString
        let row = try #require(vm.rowTarget(for: "other", store: store))
        vm.selectRow(row, store: store, performPrimary: true)
        expectRetiredPrompt(vm, store: store)
        let empty = harness.pasteboard.string(forType: .string) == nil
        #expect(empty)
    }

    @Test(arguments: [false, true])
    func footerActionsNeverFollowANewImplicitFirstResult(_ primary: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let vm = QuickAccessViewModel()
        var opens = 0
        let main = VaultSplitViewModel()
        vm.mainModel = main
        defer { withExtendedLifetime(main) {} }
        vm.onCommand = { _, _ in
            opens += 1
            return true
        }
        vm.onOpenMainWindow = { opens += 1 }
        harness.engine.storedItems = []
        try store.reloadItemsFromSharedStorage()
        await vm.prepareForPresentation(store: store)
        #expect(vm.selectedItemId == nil)
        let first = TestFixtures.login(id: "first", name: "Zulu", totp: String(repeating: "A", count: 16))
        harness.engine.storedItems = [first]
        try store.reloadItemsFromSharedStorage()
        let initial = try #require(vm.selectedItem(in: store))
        let target = try #require(vm.rowTarget(for: initial.id, store: store))
        let command = try #require(vm.commandTarget(in: store))
        #expect(vm.canPerform(.openInMainWindow, target: command, store: store))
        let other = TestFixtures.login(id: "other", name: "Alpha", totp: String(repeating: "B", count: 16))
        harness.engine.storedItems.insert(other, at: 0)
        try store.reloadItemsFromSharedStorage()
        store.recordUsage(for: other.id)
        let effective = try #require(vm.selectedItem(in: store))
        #expect(effective.id == "other")
        #expect(vm.selectedItemId == nil)
        #expect(vm.isCurrent(target, store: store))
        #expect(!vm.copyUsernameOrLabel(store: store, target: target))
        #expect(!vm.copyPrimarySecret(store: store, target: target))
        #expect(!vm.copyTotp(store: store, target: target))
        #expect(!vm.performPrimaryAction(store: store, target: target))
        #expect(!vm.perform(.openInMainWindow, target: command, store: store))
        #expect(!vm.perform(.edit, target: command, store: store))
        #expect(!vm.perform(.website, target: command, store: store))
        #expect(opens == 0)
        let empty = harness.pasteboard.string(forType: .string) == nil
        #expect(empty)
        #expect(vm.isPresented)
        let current = try #require(vm.rowTarget(for: effective.id, store: store))
        if primary {
            store.autoCopyTotp = true
            vm.totpAutoCopyDelaySeconds = 0.01
            let before = try store.totpCode(for: effective)?.code
            #expect(vm.performPrimaryAction(store: store, target: current))
            #expect(vm.selectedItemId == effective.id)
            let writes = harness.pasteboard.changeCount
            await vm.settleAutoCopyTotp()
            let after = try store.totpCode(for: effective)?.code
            let clipboard = harness.pasteboard.string(forType: .string)
            let matches = clipboard != nil && (clipboard == before || clipboard == after)
            #expect(matches)
            #expect(harness.pasteboard.changeCount > writes)
        } else {
            #expect(vm.copyPrimarySecret(store: store, target: current))
        }
    }

    @Test
    func delayedConfirmationChecksTheVersionAfterDispatch() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "one"
        let item = try #require(store.items.first)
        model.requestTrash(item, from: .detail, store: store)
        let first = try #require(model.trashTarget)
        let queued = try #require(model.confirmTrash(first, store: store))
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        await queued.value
        #expect(store.deletedItems.isEmpty)
        let replaced = try #require(store.items.first)
        model.requestTrash(replaced, from: .detail, store: store)
        let next = try #require(model.trashTarget)
        #expect(model.confirmTrash(first, store: store) == nil)
        let confirmed = try #require(model.confirmTrash(next, store: store))
        await confirmed.value
        #expect(store.deletedItems.count == 1)
        #expect(model.pendingTrash == nil)
    }

    @Test
    func quickAccessCannotCopyFromAnEqualEpochStore() async throws {
        let first = try await signedIn()
        defer { first.cleanup() }
        let second = try await signedIn()
        defer { second.cleanup() }
        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: first.store)
        vm.selectedItemId = "one"
        #expect(!vm.copyPrimarySecret(store: first.store))
        vm.repromptPassword = second.engine.expectedMasterPassword
        #expect(!(await vm.submitRepromptPassword(store: second.store)))
        #expect(vm.pendingReprompt == nil)
        #expect(second.engine.verifyMasterPasswordCallCount == 0)
        let empty = second.pasteboard.string(forType: .string) == nil
        #expect(empty)
    }

    @Test
    func aReplacementCannotSupplyTheDelayedQuickAccessCode() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let vm = QuickAccessViewModel()
        let store = harness.store
        store.autoCopyTotp = true
        vm.totpAutoCopyDelaySeconds = 0.1
        await vm.prepareForPresentation(store: store)
        vm.selectedItemId = "one"
        #expect(!vm.performPrimaryAction(store: store))
        vm.repromptPassword = harness.engine.expectedMasterPassword
        #expect(await vm.submitRepromptPassword(store: store))
        let writes = harness.pasteboard.changeCount
        harness.engine.storedItems[0].login?.totp = String(repeating: "B", count: 16)
        try store.reloadItemsFromSharedStorage()
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.pasteboard.changeCount == writes)
        withExtendedLifetime(vm) {}
    }

    @Test(arguments: [false, true])
    func retiredQuickAccessRowsCannotSelectOrCopyAcrossPresentations(_ primary: Bool) async throws {
        let first = try await signedIn()
        defer { first.cleanup() }
        let second = try await signedIn()
        defer { second.cleanup() }
        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: first.store)
        vm.selectedItemId = "one"
        let row = try #require(vm.rowTarget(for: "other", store: first.store))
        vm.dismiss()
        vm.selectRow(row, store: first.store, performPrimary: primary)
        #expect(vm.selectedItemId == "one")
        await vm.prepareForPresentation(store: first.store)
        vm.selectedItemId = "one"
        vm.selectRow(row, store: first.store, performPrimary: primary)
        #expect(vm.selectedItemId == "one")
        let old = try #require(vm.rowTarget(for: "other", store: first.store))
        vm.selectedItemId = "other"
        vm.selectedItemId = "one"
        vm.selectRow(old, store: first.store, performPrimary: primary)
        #expect(vm.selectedItemId == "one")
        let next = try #require(vm.rowTarget(for: "other", store: first.store))
        await vm.prepareForPresentation(store: second.store)
        vm.selectedItemId = "one"
        vm.selectRow(next, store: first.store, performPrimary: primary)
        #expect(vm.selectedItemId == "one")
        #expect(vm.isPresented)
        let empty = first.pasteboard.string(forType: .string) == nil && second.pasteboard.string(forType: .string) == nil
        #expect(empty)
        let current = try #require(vm.rowTarget(for: "other", store: second.store))
        vm.selectRow(current, store: second.store, performPrimary: primary)
        #expect(vm.selectedItemId == "other")
        #expect(vm.isPresented != primary)
    }
}
