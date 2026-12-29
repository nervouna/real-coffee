import AppKit
import Carbon
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct ContextualCopyTests {
    private func signedIn(_ items: [FfiVaultItem]) async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = items
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "test@example.invalid",
            masterPassword: UUID().uuidString
        )
        harness.store.autoCopyTotp = false
        return harness
    }

    private func expectClipboard(
        _ harness: TestStoreHarness,
        _ expected: String?,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let value = harness.pasteboard.string(forType: .string)
        let matches = value?.utf8.elementsEqual((expected ?? "").utf8) == true && expected != nil
        #expect(matches, sourceLocation: sourceLocation)
        #expect(harness.pasteboard.types?.contains(.concealed) == true, sourceLocation: sourceLocation)
    }

    @Test
    func allItemKindsUseTheSameExactFieldsInBothWindows() async throws {
        let login = TestFixtures.login(
            id: "login", name: "A", username: "user", password: UUID().uuidString,
            totp: String(repeating: "A", count: 16)
        )
        let api = TestFixtures.login(
            id: "api", name: "B", username: "key", password: UUID().uuidString,
            totp: String(repeating: "A", count: 16), isApiCredential: true
        )
        let card = TestFixtures.card(id: "card", name: "C")
        var identity = TestFixtures.identity(id: "identity", name: "D")
        identity.identity?.middleName = "M"
        let hidden = FfiVaultField(name: "Other", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)
        let note = TestFixtures.secureNote(id: "note", name: "E", notes: "Raw\r\nbody\n", fields: [hidden])
        var ssh = TestFixtures.sshKey(id: "ssh", name: "F")
        ssh.notes = UUID().uuidString
        ssh.fields = [hidden]
        let harness = try await signedIn([login, api, card, identity, note, ssh])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let state = VaultMenuState()
        let menu = VaultMenuContext(store: store, model: model, state: state) { true }
        let quick = QuickAccessViewModel()
        let time: UInt64 = 59
        let code = try store.totpCode(for: login, timestampSecs: time)?.code
        let cases: [(FfiVaultItem, [VaultCopyField], [String?])] = [
            (login, [.password, .username, .totp], [login.login?.password, login.login?.username, code]),
            (api, [.credential, .keyID], [api.login?.password, api.login?.username]),
            (card, [.cardNumber, .cardholder, .securityCode], [card.card?.number, card.card?.cardholderName, card.card?.code]),
            (identity, [.email, .name], [identity.identity?.email, "Alice M Example"]),
            (note, [.note, .title], [note.notes, note.name]),
            (ssh, [.publicKey, .fingerprint], [ssh.sshKey?.publicKey, ssh.sshKey?.keyFingerprint]),
        ]

        for (item, expected, values) in cases {
            model.selectedItemId = item.id
            let target = try #require(menu.target(id: item.id))
            #expect(target.copyFields == expected)
            for (index, shortcut) in VaultCopyShortcut.allCases.enumerated() {
                await quick.prepareForPresentation(store: store)
                quick.selectedItemId = item.id
                let quickTarget = try #require(quick.rowTarget(for: item.id, store: store))
                let before = harness.pasteboard.changeCount
                guard values.indices.contains(index) else {
                    #expect(!quick.copy(shortcut, store: store, target: quickTarget, timestampSecs: time))
                    #expect(harness.pasteboard.changeCount == before)
                    #expect(quick.isPresented)
                    continue
                }
                let field = expected[index]
                #expect(field.shortcut == shortcut)
                let usage = store.frecency[item.id]?.useCount ?? 0
                #expect(menu.copy(field, on: target, timestampSecs: time))
                expectClipboard(harness, values[index])
                #expect(state.copyNotice?.field == field)
                #expect(store.frecency[item.id]?.useCount == usage + 1)
                #expect(quick.copy(shortcut, store: store, target: quickTarget, timestampSecs: time))
                expectClipboard(harness, values[index])
                let feedback = quick.toastMessage == "Copied \(field.label)"
                #expect(feedback)
                #expect(!quick.isPresented)
                #expect(store.frecency[item.id]?.useCount == usage + 2)
            }
        }
    }

    @Test
    func aProtectedSshItemOnlyOffersItsPublicFields() async throws {
        var ssh = TestFixtures.sshKey(id: "ssh", name: "Item")
        ssh.reprompt = 1
        ssh.notes = UUID().uuidString
        ssh.fields = [FfiVaultField(name: "Extra", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)]
        let harness = try await signedIn([ssh])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = ssh.id
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let target = try #require(menu.target(id: ssh.id))
        #expect(!target.authorized)
        #expect(target.copyFields == [.publicKey, .fingerprint])
        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: store)
        let row = try #require(vm.rowTarget(for: ssh.id, store: store))
        vm.selectRow(row, store: store, performPrimary: true)
        #expect(!vm.isPresented)
        expectClipboard(harness, ssh.sshKey?.publicKey)
        #expect(menu.copy(.fingerprint, on: target))
        expectClipboard(harness, ssh.sshKey?.keyFingerprint)
        #expect(harness.engine.sshPrivateKeyCallCount == 0)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
    }

    @Test
    func missingFieldsNeverUseAnotherSecretOrAnEnvironmentBody() async throws {
        let hidden = FfiVaultField(name: "Extra", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)
        let login = TestFixtures.login(
            id: "login", name: "A", username: nil, password: nil,
            totp: String(repeating: "A", count: 16), uri: "https://example.invalid"
        )
        let api = TestFixtures.login(id: "api", name: "B", username: "", password: "", isApiCredential: true)
        var identity = TestFixtures.identity(id: "identity", name: "C", firstName: "", lastName: "")
        identity.identity?.email = ""
        var card = TestFixtures.card(id: "card", name: "D")
        card.card?.number = nil
        card.card?.cardholderName = nil
        let empty = TestFixtures.secureNote(id: "empty", name: "E", notes: nil, fields: [hidden])
        let config = TestFixtures.secureNote(id: "config", name: "F", notes: "KEY='literal'\n", fields: [hidden])
        let invalid = TestFixtures.secureNote(id: "invalid", name: "G", notes: "KEY='open")
        var ssh = TestFixtures.sshKey(id: "ssh", name: "H", publicKey: nil, fingerprint: nil)
        ssh.fields = [hidden]
        ssh.notes = UUID().uuidString
        let items = [login, api, identity, card, empty, config, invalid, ssh]
        let harness = try await signedIn(items)
        defer { harness.cleanup() }
        let store = harness.store
        let quick = QuickAccessViewModel()
        let model = VaultSplitViewModel()
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let untouched = harness.pasteboard.changeCount
        let expected: [[VaultCopyField]] = [[.totp], [], [], [.securityCode], [.title], [.title], [.title], []]
        for (index, item) in items.enumerated() {
            await quick.prepareForPresentation(store: store)
            quick.selectedItemId = item.id
            model.selectedItemId = item.id
            let target = try #require(menu.target(id: item.id))
            #expect(target.copyFields == expected[index])
            for slot in VaultCopyShortcut.allCases where !target.copyFields.contains(where: { $0.shortcut == slot }) {
                #expect(!quick.copy(slot, store: store))
            }
            #expect(!quick.performPrimaryAction(store: store))
            let row = try #require(quick.rowTarget(for: item.id, store: store))
            quick.selectRow(row, store: store, performPrimary: true)
            #expect(quick.isPresented)
            #expect(quick.pendingReprompt == nil)
            #expect(!menu.copy(.password, on: target))
            #expect(harness.pasteboard.changeCount == untouched)
        }
    }

    @Test
    func mainCopyRequiresTheOriginalFocusedAuthorizedTarget() async throws {
        var protected = TestFixtures.login(id: "first", name: "First", password: UUID().uuidString)
        protected.reprompt = 1
        let other = TestFixtures.login(id: "other", name: "Other", password: UUID().uuidString)
        let harness = try await signedIn([protected, other])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = protected.id
        var focused = true
        let state = VaultMenuState()
        let menu = VaultMenuContext(store: store, model: model, state: state) { focused }
        let pending = try #require(menu.target(id: protected.id))
        #expect(menu.rowTarget(for: []) == nil)
        #expect(menu.rowTarget(for: [protected.id, other.id]) == nil)
        let otherRow = try #require(menu.rowTarget(for: [other.id]))
        #expect(!menu.copy(.password, on: pending))
        #expect(!menu.copy(.password, on: otherRow))
        #expect(menu.copy(.password, on: otherRow, clickedRow: true))
        expectClipboard(harness, other.login?.password)
        #expect(model.selectedItemId == protected.id)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let unlocked = await model.submitRepromptPassword(for: protected, store: store)
        #expect(unlocked)
        #expect(!menu.copy(.password, on: pending))
        let verified = try #require(menu.target(id: protected.id))
        #expect(menu.copy(.password, on: verified))
        expectClipboard(harness, protected.login?.password)
        let writes = harness.pasteboard.changeCount
        focused = false
        #expect(!menu.copy(.password, on: verified))
        focused = true
        model.presentedEditorMode = .create(.login)
        #expect(!menu.copy(.password, on: verified))
        model.presentedEditorMode = nil
        model.isNewFolderSheetPresented = true
        #expect(!menu.copy(.password, on: verified))
        model.isNewFolderSheetPresented = false
        model.isGeneratorPresented = true
        #expect(!menu.copy(.password, on: verified))
        model.isGeneratorPresented = false
        model.searchQuery = "missing"
        #expect(!menu.copy(.password, on: verified))
        model.searchQuery = ""
        model.showSelectedPasswordInLargeType(store: store)
        #expect(model.largeTypePage(store: store) != nil)
        #expect(!menu.copy(.password, on: verified))
        model.dismissLargeType()
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        #expect(!menu.copy(.password, on: verified))
        let current = try #require(menu.target(id: protected.id))
        #expect(current.copyFields.contains(.password))
        model.selectedItemId = other.id
        model.selectedItemId = protected.id
        #expect(!menu.copy(.password, on: current))
        let currentOther = try #require(menu.target(id: other.id))
        try await store.lock()
        try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        #expect(!menu.copy(.password, on: currentOther, clickedRow: true))
        #expect(harness.pasteboard.changeCount == writes)
    }

    @Test(arguments: [false, true])
    func protectedNotesAdvertiseTheSameActionsWithoutReadingTheBody(_ biometric: Bool) async throws {
        let prose = "An ordinary note\n"
        let sources: [String?] = [nil, "", "KEY='literal'\n", "KEY='open", prose]
        let notes = sources.enumerated().map { index, source in
            var note = TestFixtures.secureNote(
                id: "note-\(index)",
                name: "Example",
                notes: source,
                fields: [FfiVaultField(name: "Extra", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)]
            )
            note.reprompt = 1
            return note
        }
        let harness = try await signedIn(notes)
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let quick = QuickAccessViewModel()
        if biometric {
            let deadline = ContinuousClock.now + .seconds(10)
            while !store.canVerifyWithBiometrics {
                guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        for item in notes {
            model.selectedItemId = item.id
            let locked = try #require(menu.target(id: item.id))
            #expect(locked.copyFields.isEmpty)
            await quick.prepareForPresentation(store: store)
            quick.selectedItemId = item.id
            let fields = VaultCopyField.quickAccessFields(for: item)
            #expect(fields == [.note, .title])
            for returnKey in [true, false] {
                let before = harness.pasteboard.changeCount
                let copied = returnKey ? quick.performPrimaryAction(store: store) : quick.copy(.primary, store: store)
                #expect(!copied)
                #expect(quick.pendingReprompt?.itemId == item.id)
                #expect(quick.toastMessage == nil)
                #expect(harness.pasteboard.changeCount == before)
                let approved: Bool
                if biometric {
                    approved = await quick.submitRepromptBiometrics(store: store)
                } else {
                    quick.repromptPassword = harness.engine.expectedMasterPassword
                    approved = await quick.submitRepromptPassword(store: store)
                }
                #expect(quick.pendingReprompt == nil)
                if item.notes == prose {
                    #expect(approved)
                    expectClipboard(harness, prose)
                } else {
                    #expect(!approved)
                    #expect(harness.pasteboard.changeCount == before)
                    let generic = quick.toastMessage == "Cannot copy Note"
                    #expect(generic)
                }
                await quick.prepareForPresentation(store: store)
                quick.selectedItemId = item.id
            }
            model.repromptPassword = harness.engine.expectedMasterPassword
            let approved = await model.submitRepromptPassword(for: item, store: store)
            #expect(approved)
            let unlocked = try #require(menu.target(id: item.id))
            let before = harness.pasteboard.changeCount
            if item.notes == prose {
                #expect(menu.copy(.note, on: unlocked))
                expectClipboard(harness, prose)
            } else {
                #expect(unlocked.copyFields == [.title])
                #expect(!menu.copy(.note, on: unlocked))
                #expect(harness.pasteboard.changeCount == before)
            }
        }
    }

    private func keyEvent(
        _ keyCode: Int,
        _ characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: UInt16(keyCode)
        ))
    }

    @Test
    func quickAccessCopyFeedbackIsVisibleWithoutTakingFocusAndExpires() async throws {
        let item = TestFixtures.login(id: "login", name: UUID().uuidString, username: UUID().uuidString)
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let store = harness.store
        let model = QuickAccessViewModel()
        let controller = QuickAccessPanelController(store: store, viewModel: model)
        controller.beginPresentation()
        await model.prepareForPresentation(store: store)
        let keyWindow = NSApp.keyWindow
        let key = try keyEvent(kVK_ANSI_C, "c", modifiers: [.command, .shift])
        #expect(controller.routeKeyDown(key, responder: nil) == nil)
        #expect(!model.isPresented)
        #expect(!controller.isVisible)
        expectClipboard(harness, item.login?.username)
        let notice = try #require(controller.copyPanel)
        let onlyField = notice.label.stringValue == "Copied Username"
        #expect(onlyField)
        #expect(notice.isVisible)
        #expect(notice.label.window === notice)
        #expect(!notice.label.isHiddenOrHasHiddenAncestor)
        #expect(!notice.label.visibleRect.isEmpty)
        #expect(notice.styleMask.contains(.nonactivatingPanel))
        #expect(notice.sharingType == .none)
        #expect(!notice.canBecomeKey)
        #expect(!notice.canBecomeMain)
        #expect(!notice.isKeyWindow)
        #expect(!notice.hidesOnDeactivate)
        #expect(notice.ignoresMouseEvents)
        #expect(NSApp.keyWindow === keyWindow)
        let deadline = ContinuousClock.now + .seconds(5)
        while notice.isVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!notice.isVisible)
        #expect(controller.copyPanel == nil)
        #expect(model.toastMessage == nil)
    }

    @Test
    func returnAndDoubleClickPreserveFollowUpAndRetireFeedbackOnReopenAndLock() async throws {
        let item = TestFixtures.login(id: "login", name: "Login", totp: String(repeating: "A", count: 16))
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let store = harness.store
        store.autoCopyTotp = true
        let model = QuickAccessViewModel()
        model.totpAutoCopyDelaySeconds = 0.05
        defer { model.cancelPendingAutoCopyTotp() }
        let controller = QuickAccessPanelController(store: store, viewModel: model)
        controller.beginPresentation()
        await model.prepareForPresentation(store: store)
        let key = try keyEvent(kVK_Return, "\r")
        let usage = store.frecency[item.id]?.useCount ?? 0
        #expect(controller.routeKeyDown(key, responder: nil) == nil)
        #expect(!model.isPresented)
        expectClipboard(harness, item.login?.password)
        let first = try #require(controller.copyPanel)
        let includesFollowUp = first.label.stringValue == "Copied Password. TOTP follows"
        #expect(includesFollowUp)
        #expect(first.isVisible)
        await model.settleAutoCopyTotp()
        #expect(store.frecency[item.id]?.useCount == usage + 2)

        controller.beginPresentation()
        #expect(!first.isVisible)
        #expect(controller.copyPanel == nil)
        await model.prepareForPresentation(store: store)
        store.autoCopyTotp = false
        let row = try #require(model.rowTarget(for: item.id, store: store))
        model.selectRow(row, store: store, performPrimary: true)
        #expect(!model.isPresented)
        expectClipboard(harness, item.login?.password)
        let second = try #require(controller.copyPanel)
        let onlyPassword = second.label.stringValue == "Copied Password"
        #expect(onlyPassword)
        #expect(second.isVisible)
        try await store.lock()
        #expect(!second.isVisible)
        #expect(controller.copyPanel == nil)
        #expect(model.toastMessage == nil)
    }

    @Test
    func unusableTotpIsAbsentFromAuthorizedMenusAndQuickAccessShortcuts() async throws {
        let item = TestFixtures.login(id: "login", name: "Login", totp: "!")
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let store = harness.store
        store.autoCopyTotp = true
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let target = try #require(menu.target(id: item.id))
        let access = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let before = harness.pasteboard.changeCount
        let chooser = try #require(LargeTypePresentation(item: item, startingAt: nil, store: store))
        #expect(!chooser.orderedFields.contains(.totp))
        #expect(LargeTypeRowMenu("totp", access: access) == nil)
        #expect(LargeTypeRowMenu("password", access: access) != nil)
        #expect(target.copyFields == [.password, .username])
        #expect(menu.rowTarget(for: [item.id])?.copyFields == target.copyFields)
        #expect(!menu.canCopy(.totp, on: target))
        #expect(menu.fieldCopy(.totp, access: access) == nil)
        #expect(!menu.copy(.totp, on: target))
        let quick = QuickAccessViewModel()
        defer { quick.cancelPendingAutoCopyTotp() }
        let controller = QuickAccessPanelController(store: store, viewModel: quick)
        controller.beginPresentation()
        await quick.prepareForPresentation(store: store)
        let row = try #require(quick.rowTarget(for: item.id, store: store))
        #expect(quick.rowCopyFields(row, store: store) == target.copyFields)
        #expect(!quick.hasTotp(item))
        let key = try keyEvent(kVK_ANSI_C, "c", modifiers: [.command, .option])
        #expect(controller.routeKeyDown(key, responder: nil) == nil)
        #expect(quick.isPresented)
        #expect(quick.pendingReprompt == nil)
        #expect(controller.copyPanel == nil)
        #expect(harness.pasteboard.changeCount == before)
        #expect(quick.performPrimaryAction(store: store))
        let notice = try #require(controller.copyPanel)
        let noFollowUp = notice.label.stringValue == "Copied Password"
        #expect(noFollowUp)
        expectClipboard(harness, item.login?.password)
        controller.beginPresentation()
        #expect(!notice.isVisible)
    }

    @Test
    func protectedInvalidTotpRequiresVerificationBeforeFailureAndFeedbackEndsWithSession() async throws {
        var item = TestFixtures.login(id: "login", name: UUID().uuidString, totp: "!")
        item.reprompt = 1
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let target = try #require(menu.target(id: item.id))
        #expect(target.copyFields.isEmpty)
        let quick = QuickAccessViewModel()
        let controller = QuickAccessPanelController(store: store, viewModel: quick)
        controller.beginPresentation()
        await quick.prepareForPresentation(store: store)
        let row = try #require(quick.rowTarget(for: item.id, store: store))
        #expect(quick.rowCopyFields(row, store: store) == [.password, .username, .totp])
        #expect(quick.hasTotp(item))
        let before = harness.pasteboard.changeCount
        let key = try keyEvent(kVK_ANSI_C, "c", modifiers: [.command, .option])
        #expect(controller.routeKeyDown(key, responder: nil) == nil)
        #expect(quick.pendingReprompt?.action == .totp(timestampSecs: nil))
        #expect(quick.toastMessage == nil)
        #expect(controller.copyPanel == nil)
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
        #expect(harness.pasteboard.changeCount == before)
        quick.repromptPassword = harness.engine.expectedMasterPassword
        #expect(!(await quick.submitRepromptPassword(store: store)))
        #expect(!quick.isPresented)
        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
        #expect(harness.pasteboard.changeCount == before)
        let notice = try #require(controller.copyPanel)
        let onlyFailure = notice.label.stringValue == "Cannot copy TOTP"
        #expect(onlyFailure)
        #expect(notice.isVisible)
        model.repromptPassword = harness.engine.expectedMasterPassword
        #expect(await model.submitRepromptPassword(for: item, store: store))
        let authorized = try #require(menu.target(id: item.id))
        #expect(authorized.copyFields == [.password, .username])
        #expect(!menu.copy(.totp, on: authorized))
        #expect(harness.pasteboard.changeCount == before)
        _ = try await store.signIn(
            baseUrl: "https://vault.example", email: "next@example.invalid", masterPassword: UUID().uuidString
        )
        #expect(!notice.isVisible)
        #expect(controller.copyPanel == nil)
        #expect(quick.toastMessage == nil)
    }

    @Test
    func quickAccessKeyEventsPreserveNativeEditingAndWriteExactlyOnce() async throws {
        let login = TestFixtures.login(id: "login", name: "One", totp: String(repeating: "A", count: 16))
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let model = QuickAccessViewModel()
        let store = harness.store
        let controller = QuickAccessPanelController(store: store, viewModel: model)
        let search = NSTextView()
        search.isFieldEditor = true
        search.string = "find"
        for shortcut in VaultCopyShortcut.allCases {
            let key = try keyEvent(kVK_ANSI_C, "c", modifiers: shortcut.modifiers)
            let action = QuickAccessKeyMap.action(
                keyCode: key.keyCode, characters: key.charactersIgnoringModifiers,
                modifiers: key.modifierFlags, isUnlocked: true, repromptPending: false
            )
            #expect(action == .copy(shortcut))
            func route() -> NSEvent? {
                controller.routeKeyDown(key, responder: search)
            }
            controller.beginPresentation()
            await model.prepareForPresentation(store: store)
            let before = harness.pasteboard.changeCount
            model.isSearchFocused = true
            search.setSelectedRange(NSRange(location: 0, length: 2))
            #expect(route() === key)
            search.setSelectedRange(NSRange(location: 0, length: 0))
            model.isSearchFocused = false
            #expect(route() === key)
            #expect(harness.pasteboard.changeCount == before)
            model.isSearchFocused = true
            let usage = store.frecency[login.id]?.useCount ?? 0
            #expect(route() == nil)
            #expect(!model.isPresented)
            #expect(store.frecency[login.id]?.useCount == usage + 1)
            #expect(route() === key)
            #expect(store.frecency[login.id]?.useCount == usage + 1)
        }
    }

    @Test
    func quickAccessCopyKeysRequireAHighlightedResultAfterReloadAndIgnoreRepeats() async throws {
        let harness = try await signedIn([])
        defer { harness.cleanup() }
        let store = harness.store
        let model = QuickAccessViewModel()
        let controller = QuickAccessPanelController(store: store, viewModel: model)
        controller.beginPresentation()
        defer { controller.dismiss() }
        await model.prepareForPresentation(store: store)
        let card = TestFixtures.card(id: UUID().uuidString, name: UUID().uuidString)
        harness.engine.storedItems = [card]
        try store.reloadItemsFromSharedStorage()
        #expect(model.selectedItemId == nil)
        let implicitFirst = model.selectedItem(in: store)?.id == card.id
        try #require(implicitFirst)
        let search = NSTextView()
        search.isFieldEditor = true
        search.setSelectedRange(NSRange(location: 0, length: 0))
        model.isSearchFocused = true
        let writes = harness.pasteboard.changeCount
        for shortcut in VaultCopyShortcut.allCases {
            let key = try keyEvent(kVK_ANSI_C, "c", modifiers: shortcut.modifiers)
            let held = try keyEvent(kVK_ANSI_C, "c", modifiers: shortcut.modifiers, isARepeat: true)
            #expect(controller.routeKeyDown(key, responder: search) === key)
            #expect(controller.routeKeyDown(held, responder: search) === held)
            #expect(model.selectedItemId == nil)
            model.selectedItemId = UUID().uuidString
            #expect(controller.routeKeyDown(key, responder: search) === key)
            model.selectedItemId = card.id
            #expect(controller.routeKeyDown(held, responder: search) == nil)
            #expect(model.isPresented)
            #expect(model.pendingReprompt == nil)
            #expect(harness.pasteboard.changeCount == writes)
            model.selectedItemId = nil
        }
    }

    @Test(arguments: [false, true])
    func retiredQuickAccessDismissesUnlessANewShowHasBegun(_ newShow: Bool) async throws {
        let login = TestFixtures.login(id: "login", name: "One", password: UUID().uuidString)
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let store = harness.store
        let model = QuickAccessViewModel()
        let controller = QuickAccessPanelController(store: store, viewModel: model)
        controller.beginPresentation()
        await model.prepareForPresentation(store: store)
        let oldInput = try #require(model.inputTarget(.search, in: store))
        let writes = harness.pasteboard.changeCount

        let finishRetirement = try #require(controller.retireForFocusLoss())
        #expect(!model.isPresented)
        #expect(!model.isCurrent(oldInput, store: store))
        #expect(!model.performPrimaryAction(store: store))

        if newShow {
            controller.beginPresentation()
        }
        let key = try keyEvent(kVK_Return, "\r")
        #expect(controller.routeKeyDown(key, responder: nil) === key)
        #expect(harness.pasteboard.changeCount == writes)

        let generation = model.repromptGeneration
        finishRetirement()
        if newShow {
            #expect(model.repromptGeneration == generation)
            await model.prepareForPresentation(store: store)
            #expect(!model.isCurrent(oldInput, store: store))
            #expect(controller.routeKeyDown(key, responder: nil) == nil)
            expectClipboard(harness, login.login?.password)
        } else {
            #expect(model.repromptGeneration == generation &+ 1)
            #expect(!model.isPresented)
            #expect(harness.pasteboard.changeCount == writes)
        }
    }

    @Test(arguments: [kVK_Return, kVK_ANSI_KeypadEnter], [false, true])
    func quickAccessKeysOnlySubmitThePendingCopy(_ keyCode: Int, _ authorized: Bool) async throws {
        var card = TestFixtures.card(id: "card", name: "Card")
        card.reprompt = 1
        let harness = try await signedIn([card])
        defer { harness.cleanup() }
        let store = harness.store
        let model = QuickAccessViewModel()
        let controller = QuickAccessPanelController(store: store, viewModel: model)
        controller.beginPresentation()
        await model.prepareForPresentation(store: store)

        let before = harness.pasteboard.changeCount
        let usage = store.frecency[card.id]?.useCount ?? 0
        let start = try keyEvent(kVK_ANSI_C, "c", modifiers: VaultCopyShortcut.tertiary.modifiers)
        #expect(controller.routeKeyDown(start, responder: nil) == nil)
        let prompt = try #require(model.pendingReprompt)
        #expect(prompt.action == .securityCode)
        let generation = model.repromptGeneration
        let password = authorized ? harness.engine.expectedMasterPassword : UUID().uuidString
        model.repromptPassword = password

        let copyKeys = try VaultCopyShortcut.allCases.map { try keyEvent(kVK_ANSI_C, "c", modifiers: $0.modifiers) }
        for key in copyKeys {
            #expect(controller.routeKeyDown(key, responder: nil) === key)
        }
        #expect(!model.performPrimaryAction(store: store))
        #expect(!model.copyPrimarySecret(store: store))
        #expect(!model.copyUsernameOrLabel(store: store))
        #expect(model.repromptGeneration == generation)
        #expect(model.pendingReprompt == prompt)
        let passwordUnchanged = model.repromptPassword == password
        #expect(passwordUnchanged)
        #expect(harness.pasteboard.changeCount == before)

        let gate = TrashMoveGate()
        defer { gate.open() }
        harness.engine.repromptGate = gate
        let submit = try keyEvent(keyCode, keyCode == kVK_Return ? "\r" : "\u{3}")
        #expect(controller.routeKeyDown(submit, responder: nil) == nil)
        try await gate.waitUntilEntered()
        #expect(model.isVerifyingReprompt)
        #expect(model.pendingReprompt == prompt)
        #expect(harness.pasteboard.changeCount == before)
        gate.open()
        let deadline = ContinuousClock.now + .seconds(10)
        while model.isVerifyingReprompt, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!model.isVerifyingReprompt)
        #expect(gate.enteredCount == 1)
        if authorized {
            #expect(!model.isPresented)
            #expect(model.pendingReprompt == nil)
            expectClipboard(harness, card.card?.code)
            #expect(store.frecency[card.id]?.useCount == usage + 1)
        } else {
            for key in copyKeys {
                #expect(controller.routeKeyDown(key, responder: nil) === key)
            }
            #expect(model.isPresented)
            #expect(model.pendingReprompt == prompt)
            #expect(model.repromptGeneration == generation)
            #expect(harness.pasteboard.changeCount == before)
        }
    }

    @Test(arguments: [false, true])
    func replacingACardCopyDuringVerificationRequiresFreshConsentAndTheOriginalClipboard(
        _ changeClipboard: Bool
    ) async throws {
        var card = TestFixtures.card(id: UUID().uuidString, name: UUID().uuidString)
        card.reprompt = 1
        let harness = try await signedIn([card])
        defer { harness.cleanup() }
        let store = harness.store
        let model = QuickAccessViewModel()
        await model.prepareForPresentation(store: store)
        #expect(!model.copy(.tertiary, store: store))
        try #require(model.pendingReprompt?.action == .securityCode)
        let gate = TrashMoveGate()
        defer { gate.open() }
        harness.engine.repromptGate = gate
        model.repromptPassword = harness.engine.expectedMasterPassword
        let original = Task { await model.submitRepromptPassword(store: store) }
        try await gate.waitUntilEntered()
        if changeClipboard {
            _ = store.copySensitive(UUID().uuidString)
        }
        let writes = harness.pasteboard.changeCount
        #expect(!model.copyPrimarySecret(store: store))
        gate.open()
        #expect(!(await original.value))
        #expect(harness.pasteboard.changeCount == writes)
        #expect(model.toastMessage == nil)
        #expect(model.repromptPassword.isEmpty)
        if changeClipboard {
            #expect(!model.isPresented)
            #expect(model.pendingReprompt == nil)
            return
        }
        #expect(model.pendingReprompt?.action == .secret)
        model.repromptPassword = harness.engine.expectedMasterPassword
        #expect(await model.submitRepromptPassword(store: store))
        #expect(harness.engine.verifyMasterPasswordCallCount == 2)
        expectClipboard(harness, card.card?.number)
    }

    @Test
    func textSelectionAndEditorsOwnCopyExceptAnEmptyQuickAccessSearchSelection() {
        let editor = NSTextView()
        editor.string = "word"
        editor.isEditable = true
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(!VaultCopyFocus.allows(editor))
        #expect(!VaultCopyFocus.allows(editor, quickSearch: true))
        editor.isFieldEditor = true
        #expect(!VaultCopyFocus.allows(editor))
        #expect(VaultCopyFocus.allows(editor, quickSearch: true))
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        #expect(!VaultCopyFocus.allows(editor, quickSearch: true))
        #expect(!VaultCopyFocus.allows(editor))
        editor.isFieldEditor = false
        editor.isEditable = false
        editor.isSelectable = true
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        #expect(!VaultCopyFocus.allows(editor))
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(VaultCopyFocus.allows(editor))
        #expect(!VaultCopyFocus.allows(NSSecureTextField()))
    }

    @Test
    func theNativeEditResponderAndItemMenuUseOnePrimaryAction() async throws {
        let login = TestFixtures.login(id: "item", name: "Login", password: UUID().uuidString)
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        let state = VaultMenuState()
        let menu = VaultMenuContext(store: harness.store, model: model, state: state) { true }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        content.addSubview(state.marker)
        let original = window.nextResponder
        let responder = VaultCopyResponder()
        responder.context = menu
        responder.attach(to: window)
        defer { responder.attach(to: nil) }
        #expect(window.nextResponder === responder)
        #expect(responder.nextResponder === original)
        let entry = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        entry.keyEquivalentModifierMask = .command
        let edit = NSMenu(title: "Edit")
        entry.target = responder
        edit.addItem(entry)
        #expect(responder.validateMenuItem(entry))
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "c",
            charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)
        ))
        let usage = harness.store.frecency[login.id]?.useCount ?? 0
        #expect(edit.performKeyEquivalent(with: key))
        #expect(harness.store.frecency[login.id]?.useCount == usage + 1)
        expectClipboard(harness, login.login?.password)
        let target = try #require(menu.target(id: login.id))
        #expect(menu.copy(.password, on: target))
        #expect(harness.store.frecency[login.id]?.useCount == usage + 2)
        let writes = harness.pasteboard.changeCount
        model.presentedEditorMode = .create(.login)
        #expect(!responder.validateMenuItem(entry))
        responder.copy(nil)
        model.presentedEditorMode = nil
        model.selectedItemId = nil
        #expect(!responder.validateMenuItem(entry))
        responder.copy(nil)
        #expect(harness.pasteboard.changeCount == writes)
        model.selectedItemId = login.id
        #expect(responder.validateMenuItem(entry))
        model.selectedItemId = nil
        model.selectedItemId = login.id
        responder.copy(entry)
        #expect(harness.pasteboard.changeCount == writes)
        let replacement = VaultCopyResponder()
        replacement.context = menu
        replacement.attach(to: window)
        responder.attach(to: nil)
        #expect(window.nextResponder === replacement)
        #expect(replacement.nextResponder === original)
        #expect(!responder.validateMenuItem(entry))
        replacement.attach(to: nil)
        #expect(window.nextResponder === original)
    }

    private final class FieldClickWindow: NSWindow {
        var click: NSEvent?
        override var currentEvent: NSEvent? { click ?? super.currentEvent }
    }

    @Test(arguments: [false, true])
    func fieldMenusYieldToLiveTextSelectionAndEditing(_ controlClick: Bool) async throws {
        let login = TestFixtures.login(id: UUID().uuidString, name: UUID().uuidString, password: UUID().uuidString)
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        let state = VaultMenuState()
        let context = VaultMenuContext(store: store, model: model, state: state) { true }
        let access = try #require(VaultDetailAccess(store: store, model: model, item: login))
        let window = FieldClickWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.click = nil
            window.close()
        }
        let content = try #require(window.contentView)
        let editor = NSTextView(frame: content.bounds)
        editor.string = UUID().uuidString
        let view = LargeTypeRowMenu.Target(frame: content.bounds)
        view.command = try #require(LargeTypeRowMenu("password", access: access))
        view.fieldCopy = try #require(context.fieldCopy(.password, access: access))
        content.addSubview(state.marker)
        content.addSubview(editor)
        content.addSubview(view)
        let point = NSPoint(x: 20, y: 20)
        let event = try #require(NSEvent.mouseEvent(
            with: controlClick ? .leftMouseDown : .rightMouseDown, location: point,
            modifierFlags: controlClick ? .control : [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        window.click = event
        #expect(view.hitTest(point) === view)
        let menu = try #require(view.menu(for: event))
        try #require(menu.items.count == 2)
        let writes = harness.pasteboard.changeCount
        for editing in [true, false] {
            editor.isEditable = editing
            editor.isSelectable = true
            try #require(window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: 0, length: editing ? 0 : 2))
            try #require(window.firstResponder === editor)
            #expect(view.hitTest(point) == nil)
            #expect(view.menu(for: event) == nil)
            menu.performActionForItem(at: 1)
            #expect(harness.pasteboard.changeCount == writes)
        }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(view.hitTest(point) === view)
        let restored = try #require(view.menu(for: event))
        try #require(restored.items.count == 2)
        restored.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId != nil)
        model.dismissLargeType()
        restored.performActionForItem(at: 1)
        expectClipboard(harness, login.login?.password)
    }

    @Test
    func secondaryAndControlClicksKeepTheirOriginalFieldAfterRowReuse() async throws {
        var login = TestFixtures.login(
            id: "one", name: "Login", username: UUID().uuidString, password: UUID().uuidString
        )
        login.reprompt = 1
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let access = try #require(VaultDetailAccess(store: store, model: model, item: login))
        let view = LargeTypeRowMenu.Target()
        let initial = harness.pasteboard.changeCount
        #expect(menu.fieldCopy(.password, access: access) == nil)
        #expect(LargeTypeRowMenu("password", access: access) == nil)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let verified = await model.submitRepromptPassword(for: login, store: store)
        try #require(verified)
        view.command = try #require(LargeTypeRowMenu("password", access: access))
        view.fieldCopy = try #require(menu.fieldCopy(.password, access: access))
        let password = try view.menuForSecondaryClick()
        let repeated = try view.menuForSecondaryClick()
        #expect(password !== repeated)
        #expect(password.items.map(\.title) == ["Show in Large Type", "Copy Password"])
        let original = try #require(password.item(withTitle: "Copy Password"))
        #expect(original !== repeated.item(withTitle: "Copy Password"))
        #expect(original.toolTip == VaultCopyField.password.hint)
        #expect(original.target === view)
        #expect((original.representedObject as? VaultFieldCopy)?.field == .password)

        func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) throws -> NSMenu? {
            let event = NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            )
            return view.menu(for: try #require(event))
        }

        let primary = try click(.leftMouseDown)
        let drag = try click(.leftMouseDragged, .control)
        #expect(primary == nil)
        #expect(drag == nil)
        view.command = nil
        view.fieldCopy = try #require(menu.fieldCopy(.username, access: access))
        let control = try click(.leftMouseDown, .control)
        let username = try #require(control)
        #expect(username.items.map(\.title) == ["Copy Username"])
        #expect(view.menu == nil)
        #expect(password.items.last === original)
        #expect(original.menu === password)
        #expect(harness.pasteboard.changeCount == initial)
        password.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: store)?.label == "Password")
        #expect(harness.pasteboard.changeCount == initial)
        model.dismissLargeType()
        password.performActionForItem(at: 1)
        expectClipboard(harness, login.login?.password)
        username.performActionForItem(at: 0)
        expectClipboard(harness, login.login?.username)

        view.fieldCopy = nil
        let empty = try click(.rightMouseDown)
        #expect(empty == nil)
        model.selectedItemId = nil
        model.selectedItemId = login.id
        model.repromptPassword = harness.engine.expectedMasterPassword
        let reverified = await model.submitRepromptPassword(for: login, store: store)
        try #require(reverified)
        let count = harness.pasteboard.changeCount
        password.performActionForItem(at: 0)
        password.performActionForItem(at: 1)
        username.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)
        #expect(harness.pasteboard.changeCount == count)
    }

    @Test
    func retainedFieldMenusAndQuickAccessRowsCannotRedirectAfterReplacement() async throws {
        let login = TestFixtures.login(id: "first", name: "Alpha", password: UUID().uuidString)
        let other = TestFixtures.login(id: "other", name: "Beta", password: UUID().uuidString)
        let harness = try await signedIn([login, other])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let access = try #require(VaultDetailAccess(store: store, model: model, item: login))
        let action = try #require(menu.fieldCopy(.password, access: access))
        let view = LargeTypeRowMenu.Target()
        view.command = try #require(LargeTypeRowMenu("password", access: access))
        view.fieldCopy = action
        let original = try view.menuForSecondaryClick()
        #expect(view.menu == nil)
        #expect(original.items.map(\.title) == ["Show in Large Type", "Copy Password"])
        #expect(original.items.allSatisfy { $0.keyEquivalent.isEmpty })
        original.performActionForItem(at: 1)
        expectClipboard(harness, login.login?.password)
        let quick = QuickAccessViewModel()
        await quick.prepareForPresentation(store: store)
        quick.selectedItemId = login.id
        let target = try #require(quick.rowTarget(for: login.id, store: store))
        let version = harness.pasteboard.changeCount
        quick.updateSearchQuery("Alpha", in: store)
        quick.updateSearchQuery("", in: store)
        #expect(!quick.copy(.primary, store: store, target: target))
        let refreshed = try #require(quick.rowTarget(for: login.id, store: store))
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        original.performActionForItem(at: 1)
        #expect(!quick.copy(.primary, store: store, target: refreshed))
        #expect(harness.pasteboard.changeCount == version)
        let row = try #require(quick.rowTarget(for: other.id, store: store))
        #expect(quick.copyFromRow(.primary, target: row, store: store))
        expectClipboard(harness, other.login?.password)
    }

    enum Interruption: CaseIterable, Sendable {
        case query, selection, lock, pasteboard, replacement, dismiss, resign
    }

    @Test(arguments: Interruption.allCases)
    func pendingCardCopyCannotOutliveItsQueryOrReplaceNewerClipboard(_ interruption: Interruption) async throws {
        var card = TestFixtures.card(id: "card", name: "Card")
        card.reprompt = 1
        let other = TestFixtures.login(id: "second", name: "Different")
        let harness = try await signedIn([card, other])
        defer { harness.cleanup() }
        let store = harness.store
        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: store)
        vm.updateSearchQuery("card", in: store)
        let gate = TrashMoveGate()
        defer { gate.open() }
        harness.engine.repromptGate = gate
        #expect(!vm.copy(.tertiary, store: store))
        #expect(vm.pendingReprompt != nil)
        vm.repromptPassword = harness.engine.expectedMasterPassword
        let operation = Task { await vm.submitRepromptPassword(store: store) }
        try await gate.waitUntilEntered()
        switch interruption {
        case .query:
            vm.searchQuery = "different"
            vm.searchQuery = "card"
        case .selection:
            vm.selectedItemId = "second"
            vm.selectedItemId = "card"
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .pasteboard:
            _ = store.copySensitive(UUID().uuidString)
        case .replacement:
            harness.engine.storedItems[0].card?.code = UUID().uuidString
            try store.reloadItemsFromSharedStorage()
        case .dismiss:
            vm.dismiss()
        case .resign:
            vm.retireForFocusLoss()
            #expect(vm.inputTarget(.search, in: store) == nil)
            #expect(!vm.isPresented)
            #expect(!vm.copy(.secondary, store: store))
        }
        let newest = harness.pasteboard.changeCount
        gate.open()
        #expect(!(await operation.value))
        #expect(harness.pasteboard.changeCount == newest)
        #expect(vm.pendingReprompt == nil)
        await vm.prepareForPresentation(store: store)
        vm.selectedItemId = card.id
        #expect(!vm.copy(.tertiary, store: store))
        vm.repromptPassword = harness.engine.expectedMasterPassword
        #expect(await vm.submitRepromptPassword(store: store))
        expectClipboard(harness, harness.engine.storedItems[0].card?.code)
        let feedback = vm.toastMessage == "Copied Security Code"
        #expect(feedback)
    }
}
