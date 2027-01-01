import AppKit
@testable import RealCoffeeKit
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct VaultTrashDeletionTests {
    @MainActor
    private final class Fixture {
        let harness: TestStoreHarness
        let model = VaultSplitViewModel()
        let state = VaultMenuState()
        var focused = true
        var store: VaultStore { harness.store }
        var engine: TestVaultEngine { harness.engine }
        var menu: VaultMenuContext {
            VaultMenuContext(store: store, model: model, state: state) { [weak self] in self?.focused == true }
        }

        static func row(_ id: String) -> FfiVaultItem {
            TestFixtures.login(
                id: id, name: "Row \(id)", username: nil, password: nil, revisionDate: "2026-12-05T00:00:00.010Z",
                deletedDate: "2026-12-05T01:00:00Z"
            )
        }

        init(_ ids: [String] = ["a", "b", "c"], userDefaults: UserDefaults? = nil) async throws {
            harness = TestStoreHarness.make(userDefaults: userDefaults)
            engine.storedItems = ids.map { Self.row($0) }
            try await signIn()
            model.selectedSection = .trash
        }

        func signIn(_ email: String = "trash@example.invalid") async throws {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: email, masterPassword: UUID().uuidString
            )
        }

        func select(_ ids: Set<String>) {
            menu.itemSelection(for: model.filteredItems(in: store)).wrappedValue = ids
        }

        func empty() throws -> VaultMenuPrompt {
            let request = try #require(menu.emptyTrashTarget)
            menu.requestPermanentDeletion(request)
            return try #require(state.pending)
        }

        func start() throws -> Task<Void, Never> {
            let prompt = try empty()
            return try #require(menu.confirm(prompt))
        }

        func replaceTokens(inEngine: Bool = false) throws -> FfiSessionTokens {
            let tokens = try store.keychainStore.loadSessionTokens()
            var replacement = try #require(tokens)
            replacement.accessToken = UUID().uuidString
            replacement.refreshToken = UUID().uuidString
            try store.keychainStore.saveSessionTokens(replacement)
            if inEngine { try engine.attachSession(tokens: replacement) }
            return replacement
        }

        func cleanup() {
            engine.trashReadGate?.open()
            engine.trashResponseGate?.open()
            engine.trashWriteGate?.open()
            harness.cleanup()
        }
    }

    @Test
    func emptyAndUnverifiableScopesCannotBeConfirmed() async throws {
        let f = try await Fixture([])
        defer { f.cleanup() }
        #expect(f.menu.emptyTrashTarget == nil)
        var rows = [Fixture.row("a")]
        rows[0].revisionDate = nil
        var invalid = Fixture.row("b")
        invalid.deletedDate = "not a date"
        rows.append(invalid)
        var shared = Fixture.row("c")
        shared.organizationId = "other"
        rows.append(shared)
        rows.append(Fixture.row("../item"))
        for row in rows {
            f.engine.storedItems = [row]
            try f.store.reloadItemsFromSharedStorage()
            #expect(f.menu.emptyTrashTarget == nil)
            let target = try #require(f.menu.target(id: row.id))
            #expect(!target.permits(.delete))
            f.menu.perform(.delete, on: target)
            #expect(f.state.pending == nil)
        }
        f.engine.storedItems = [Fixture.row("a"), Fixture.row("a")]
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.menu.emptyTrashTarget == nil)
        #expect(f.engine.trashEvents.isEmpty)
    }

    @Test
    func localUnlockWithoutSessionKeepsTrashReadableButCannotStageDeletion() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        try await f.store.lock()
        try f.store.keychainStore.deleteSessionTokens()
        f.engine.storedSessionTokens = nil
        try await f.store.bootstrap()
        try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        #expect(f.store.status == .unlocked)
        #expect(f.store.deletedItems.map(\.id) == ["a", "b", "c"])
        #expect(!f.store.canDeleteTrash)
        #expect(f.menu.emptyTrashTarget == nil)
        f.select(["a"])
        let row = try #require(f.menu.target(id: "a"))
        let detail = try #require(VaultDetailAccess(store: f.store, model: f.model, id: "a"))
        #expect(!row.permits(.delete))
        #expect(!detail.canDeletePermanently)
        f.menu.perform(.delete, on: row)
        #expect(f.state.pending == nil)
        f.select(["a", "b"])
        let selection = try #require(f.menu.batchTarget())
        #expect(f.menu.permanentDeletionTarget(selection) == nil)
        #expect(f.store.trashDeletion == nil)
        #expect(f.engine.trashEvents.isEmpty)
        try await f.signIn()
        #expect(f.store.canDeleteTrash)
        #expect(f.menu.emptyTrashTarget?.items.count == 3)
        #expect(f.engine.trashEvents.isEmpty)
    }

    @Test
    func losingTheAttachedSessionInvalidatesAnOpenTrashPrompt() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let prompt = try f.empty()
        f.engine.storedSessionTokens = nil
        #expect(!prompt.isCurrent)
        #expect(f.menu.confirm(prompt) == nil)
        #expect(f.state.pending == nil)
        #expect(f.store.trashDeletion == nil)
        #expect(f.engine.trashEvents.isEmpty)
    }

    @Test
    func emptyTrashRequiresEveryStoredTrashRowButNotUnreadableActiveRows() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedItems.append(TestFixtures.login(id: "active", name: "Active"))
        f.engine.unreadableItemIDs = ["active"]
        try f.store.reloadItemsFromSharedStorage()
        let prompt = try f.empty()
        f.engine.unreadableItemIDs.insert("c")
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.menu.confirm(prompt) == nil)
        #expect(f.menu.emptyTrashTarget == nil)
        #expect(f.store.deletedItems.count == 2)
        f.select(["a", "b"])
        let batch = try #require(f.menu.batchTarget())
        #expect(f.menu.permanentDeletionTarget(batch)?.items.count == 2)
        #expect(f.engine.trashEvents.isEmpty)
    }

    @Test(arguments: [true, false])
    func syncInvalidatesSingleRowConsentEvenWhenTheRowIsUnchanged(_ fails: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a"])
        let target = try #require(f.menu.target(id: "a"))
        f.menu.perform(.delete, on: target)
        let prompt = try #require(f.state.pending)
        f.focused = false
        #expect(f.menu.confirm(prompt) == nil)
        if fails {
            f.engine.syncFailure = .Network(message: "Synthetic sync failure")
            let result = try? await f.store.sync()
            #expect(result == nil)
        } else {
            f.engine.reportsUnchanged = true
            _ = try await f.store.refreshIfChanged()
        }
        f.focused = true
        #expect(f.menu.resumeConfirmation() == nil)
        #expect(f.state.pending == nil)
        #expect(f.engine.trashEvents.isEmpty)
        let fresh = try #require(f.menu.target(id: "a"))
        f.menu.perform(.delete, on: fresh)
        #expect(f.state.pending != nil)
    }

    @Test
    func filteredEmptyTrashCountsAllItemsAndDefaultsToCancel() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.model.searchQuery = "Row a"
        #expect(f.model.filteredItems(in: f.store).map(\.id) == ["a"])
        let prompt = try f.empty()
        let title = try #require(f.menu.title(for: prompt))
        #expect(title == "Permanently delete all 3 items in Trash?")
        #expect(prompt.message.contains("hidden by search"))
        #expect(prompt.message.contains("cannot be undone"))
        let alert = prompt.alert(title: title)
        let cancel = try #require(alert.buttons.first)
        let confirm = try #require(alert.buttons.last)
        #expect(cancel.title == "Cancel")
        #expect(confirm.title == "Empty Trash")
        #expect(confirm.hasDestructiveAction)
        #expect(confirm.keyEquivalent.isEmpty)
        let defaultButton = try #require(alert.window.defaultButtonCell)
        #expect(defaultButton === cancel.cell)
        f.menu.cancel(prompt)
        #expect(f.menu.confirm(prompt) == nil)
        #expect(f.engine.trashEvents.isEmpty)
        let next = try f.empty()
        let run = try #require(f.menu.confirm(next))
        #expect(f.menu.confirm(next) == nil)
        #expect(f.menu.resumeConfirmation() == nil)
        await run.value
        #expect(f.engine.trashEvents == [.read("a"), .write("a"), .read("b"), .write("b"), .read("c"), .write("c")])
        #expect(f.store.deletedItems.isEmpty)
        #expect(f.store.trashDeletion?.deleted == 3)
        #expect(f.menu.emptyTrashTarget == nil)
    }

    @Test
    func clickedRowsAndSelectedRowsKeepDistinctNamedScopes() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        let selected = try #require(f.menu.batchTarget())
        let selectedRow = try #require(f.menu.batchTarget(for: ["b"]))
        #expect(selected == selectedRow)
        let outside = try #require(f.menu.batchTarget(for: ["c"]))
        let one = try #require(f.menu.permanentDeletionTarget(outside))
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51
        ))
        f.menu.requestPermanentDeletion(one, event: event)
        #expect(f.state.pending == nil)
        f.menu.requestPermanentDeletion(one)
        let named = try #require(f.state.pending)
        #expect(f.menu.title(for: named) == "Permanently delete \"Row c\"?")
        #expect(named.command == "Delete Permanently")
        await f.menu.confirm(named)?.value
        #expect(f.engine.trashWriteIDs == ["c"])
        #expect(f.model.listSelection.ids == ["a", "b"])
        let batch = try #require(f.menu.batchTarget())
        let request = try #require(f.menu.permanentDeletionTarget(batch))
        f.menu.requestPermanentDeletion(request)
        let prompt = try #require(f.state.pending)
        #expect(f.menu.title(for: prompt) == "Permanently delete 2 selected items?")
        #expect(prompt.message.contains("Only the 2 selected items"))
        await f.menu.confirm(prompt)?.value
        #expect(f.engine.trashWriteIDs == ["c", "a", "b"])
        #expect(f.model.listSelection.ids.isEmpty)
    }

    @Test
    func staleTargetsFocusAndReplacementCannotStartWrites() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let request = try #require(f.menu.emptyTrashTarget)
        f.focused = false
        f.menu.requestPermanentDeletion(request)
        #expect(f.state.pending == nil)
        f.focused = true
        let first = try f.empty()
        f.engine.storedItems.append(Fixture.row("d"))
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.menu.confirm(first) == nil)
        let changed = try f.empty()
        f.engine.storedItems[1].revisionDate = "2026-12-06T00:00:00Z"
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.menu.confirm(changed) == nil)
        let restored = try f.empty()
        f.engine.storedItems[1].deletedDate = nil
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.menu.confirm(restored) == nil)
        let previous = try f.empty()
        try await f.signIn("replacement@example.invalid")
        #expect(f.menu.confirm(previous) == nil)
        let locked = try f.empty()
        try await f.store.lock()
        #expect(f.menu.confirm(locked) == nil)
        #expect(f.engine.trashEvents.isEmpty)
    }

    @Test
    func laterArrivalsAreExcludedAndChangedRowsAreSkipped() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        f.engine.trashWriteGate = gate
        let task = try f.start()
        try await gate.waitUntilEntered()
        f.engine.storedItems[1].deletedDate = nil
        f.engine.storedItems[2].deletedDate = "2026-12-06T01:00:00Z"
        f.engine.storedItems[2].revisionDate = "2026-12-06T01:00:00Z"
        f.engine.storedItems.append(Fixture.row("d"))
        try f.store.reloadItemsFromSharedStorage()
        gate.open()
        await task.value
        #expect(f.engine.trashEvents == [.read("a"), .write("a")])
        #expect(f.store.items.map(\.id) == ["b"])
        #expect(f.store.deletedItems.map(\.id) == ["c", "d"])
        let progress = try #require(f.store.trashDeletion)
        #expect(progress.deleted == 1)
        #expect(progress.skipped == 2)
        #expect(progress.total == 3)
        #expect(progress.unprocessed == 0)
        #expect(progress.isFinished)
    }

    @Test(arguments: [false, true])
    func stopCancelsAReadAndAllowsOnlyASentWriteToFinish(_ writing: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let before = f.engine.syncCallCount
        let gate = TrashMoveGate()
        if writing {
            f.engine.trashWriteGate = gate
            f.engine.trashWriteGateIndex = 2
        } else {
            f.engine.trashReadGate = gate
            f.engine.trashReadGateIndex = 2
        }
        let task = try f.start()
        try await gate.waitUntilEntered()
        let progress = try #require(f.store.trashDeletion)
        #expect(progress.processed == 1)
        #expect(progress.total == 3)
        #expect(f.engine.trashReadIDs == ["a", "b"])
        #expect(f.menu.emptyTrashTarget == nil)
        #expect(!f.menu.isAvailable)
        #expect(f.menu.canLock)
        f.store.dismissTrashDeletion(progress)
        #expect(f.store.trashDeletion === progress)
        progress.stop()
        progress.stop()
        #expect(progress.isStopping)
        gate.open()
        await task.value
        let expected = writing ? ["a", "b"] : ["a"]
        #expect(f.engine.trashWriteIDs == expected)
        #expect(f.engine.trashReadIDs == ["a", "b"])
        #expect(progress.deleted == expected.count)
        #expect(progress.unprocessed == 3 - expected.count)
        #expect(progress.isFinished)
        #expect(!progress.refreshFailed)
        #expect(f.engine.syncCallCount == before + 1)
        f.store.dismissTrashDeletion(progress)
        #expect(f.store.trashDeletion == nil)
    }

    @Test
    func aQueuedConfirmationCannotFollowAnAccountOrFilterChange() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let run = try f.start()
        f.model.searchQuery = "Row b"
        await run.value
        #expect(f.engine.trashEvents.isEmpty)
        let keychain = KeychainStore(
            service: "io.damao.realcoffee.apptest", accessGroup: nil, backend: f.harness.keychainBackend
        )
        let prompt = try f.empty()
        try keychain.saveAccountMetadata(KeychainAccountMetadata(
            baseUrl: "https://vault.invalid", email: "replacement@example.invalid", deviceId: UUID().uuidString
        ))
        let task = try #require(f.menu.confirm(prompt))
        await task.value
        #expect(f.engine.trashEvents.isEmpty)
        #expect(f.store.deletedItems.count == 3)
        #expect(f.store.trashDeletion?.refreshFailed == true)
    }

    @Test
    func sharedAccountReplacementDuringTheReadStopsBeforeTheWrite() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        f.engine.trashReadGate = gate
        let task = try f.start()
        try await gate.waitUntilEntered()
        let keychain = KeychainStore(
            service: "io.damao.realcoffee.apptest", accessGroup: nil, backend: f.harness.keychainBackend
        )
        try keychain.saveAccountMetadata(KeychainAccountMetadata(
            baseUrl: "https://vault.invalid", email: "replacement@example.invalid", deviceId: UUID().uuidString
        ))
        gate.open()
        await task.value
        #expect(f.engine.trashEvents == [.read("a")])
        #expect(f.store.deletedItems.count == 3)
        #expect(f.store.trashDeletion?.failed == 1)
        #expect(f.store.trashDeletion?.unprocessed == 2)
        #expect(f.store.trashDeletion?.refreshFailed == true)
    }

    @Test
    func replacingOnlyTheKeychainTokensDuringReadRefusesTheWrite() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        f.engine.trashReadGate = gate
        let before = f.engine.syncCallCount
        let task = try f.start()
        try await gate.waitUntilEntered()
        let replacement = try f.replaceTokens()
        gate.open()
        await task.value
        let preserved = try f.store.keychainStore.loadSessionTokens() == replacement
        #expect(preserved)
        #expect(f.engine.trashEvents == [.read("a")])
        #expect(f.engine.syncCallCount == before)
        #expect(f.store.trashDeletion?.failed == 1)
        #expect(f.store.trashDeletion?.unprocessed == 2)
        #expect(f.store.trashDeletion?.refreshFailed == true)
    }

    @Test(arguments: [FfiTrashOutcome.deleted, .failed, .skipped], [false, true])
    func replacingTheSessionBetweenItemsCannotAuthorizeTheNextRead(
        _ outcome: FfiTrashOutcome, _ updateEngine: Bool
    ) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        f.engine.trashResponseGate = gate
        f.engine.trashOutcomes["a"] = outcome
        let before = f.engine.syncCallCount
        let task = try f.start()
        try await gate.waitUntilEntered()
        let replacement = try f.replaceTokens(inEngine: updateEngine)
        gate.open()
        await task.value
        let preserved = try f.store.keychainStore.loadSessionTokens() == replacement
        #expect(preserved)
        #expect(f.engine.trashReadIDs == ["a"])
        let writes = outcome == .skipped ? [] : ["a"]
        #expect(f.engine.trashWriteIDs == writes)
        #expect(f.engine.syncCallCount == before)
        let report = try #require(f.store.trashDeletion)
        #expect(report.processed == 1)
        #expect(report.unprocessed == 2)
        #expect(report.refreshFailed)
        #expect(report.deleted == (outcome == .deleted ? 1 : 0))
    }

    @Test
    func replacingTokensDuringRefreshCannotPublishItsSnapshotOrOverwriteTheKeychain() async throws {
        let f = try await Fixture(["a"])
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        f.engine.trashOutcomes["a"] = .skipped
        f.engine.serverTrashDates["a"] = ("2026-12-06T00:00:00Z", "2026-12-06T01:00:00Z")
        let original = f.store.itemVersion(for: "a")
        let task = try f.start()
        try await gate.waitUntilEntered()
        let replacement = try f.replaceTokens()
        gate.open()
        await task.value
        let preserved = try f.store.keychainStore.loadSessionTokens() == replacement
        #expect(preserved)
        #expect(f.store.itemVersion(for: "a") == original)
        #expect(f.store.trashDeletion?.refreshFailed == true)
        #expect(f.engine.trashWriteIDs.isEmpty)
    }

    @Test(arguments: [false, true])
    func aSharedDatabaseReplacementCannotBeLoadedAfterDeletion(_ detectedBeforeSync: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        f.engine.trashResponseGate = gate
        f.engine.trashOutcomes["a"] = .unknown
        let before = f.engine.syncCallCount
        let task = try f.start()
        try await gate.waitUntilEntered()
        f.engine.storedItems = [TestFixtures.login(id: "other", name: "Other account")]
        f.engine.trashAccountChanged = detectedBeforeSync
        f.engine.syncFailure = .Conflict(message: "Synthetic account changed")
        gate.open()
        await task.value
        #expect(f.engine.syncCallCount == before + (detectedBeforeSync ? 0 : 1))
        #expect(f.store.items.isEmpty)
        #expect(f.store.deletedItems.map(\.id) == ["a", "b", "c"])
        #expect(f.store.trashDeletion?.refreshFailed == true)
        #expect(f.engine.trashReadIDs == ["a"])
    }

    private func stageAbandonedRegistration(_ f: Fixture) async throws {
        let handle = Data(UUID().uuidString.utf8)
        let ticket = f.store.beginPasskeyRegistration(
            userHandle: handle, attachesToExistingItem: false, now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let result = await f.store.abandonPasskeyRegistration(ticket)
        guard case .notFound = result else {
            Issue.record("The synthetic registration must still be pending")
            throw CancellationError()
        }
        var owner = TestFixtures.login(id: "registration", name: "Registration", username: nil, password: nil)
        owner.login?.fido2Credentials = [FfiVaultFido2Credential(
            credentialId: nil, keyType: nil, keyAlgorithm: nil, keyCurve: nil, keyValue: nil,
            rpId: "example.invalid", userHandle: AutoFillCredentialMapper.encodeBase64Url(handle),
            userName: nil, counter: nil, rpName: nil, userDisplayName: nil,
            discoverable: nil, creationDate: ticket.creationDate
        )]
        f.engine.storedItems.append(owner)
    }

    @Test(arguments: [false, true])
    func activationAndOrdinarySyncCannotSettleOtherWritesThroughStop(_ writing: Bool) async throws {
        let suite = "io.damao.realcoffee.trash.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try await Fixture(["a", "b"], userDefaults: defaults)
        defer {
            f.store.automaticSyncEnabled = false
            f.cleanup()
        }
        try await stageAbandonedRegistration(f)
        f.store.automaticSyncEnabled = true
        let gate = TrashMoveGate()
        if writing {
            f.engine.trashWriteGate = gate
        } else {
            f.engine.trashReadGate = gate
        }
        let before = f.engine.syncCallCount
        let task = try f.start()
        try await gate.waitUntilEntered()
        let operation = try #require(f.store.trashDeletion)
        for stopping in [false, true] {
            if stopping { operation.stop() }
            f.store.appDidBecomeActive()
            await f.store.settleAutomaticSync()
            await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
                _ = try await f.store.sync()
            }
            await #expect(throws: VaultStoreError.syncAlreadyInProgress) {
                _ = try await f.store.refreshIfChanged()
            }
            #expect(f.store.isDeletingTrash)
            #expect(operation.isStopping == stopping)
            #expect(f.engine.syncCallCount == before)
            #expect(f.engine.ordinaryDeleteCallCount == 0)
        }
        gate.open()
        await task.value
        #expect(!f.store.isDeletingTrash)
        #expect(!operation.refreshFailed)
        #expect(f.engine.syncCallCount == before + 1)
        #expect(f.engine.trashSyncEpochs == [0])
        #expect(f.engine.trashReadIDs == ["a"])
        let sent = writing ? ["a"] : []
        #expect(f.engine.trashWriteIDs == sent)
        #expect(f.engine.ordinaryDeleteCallCount == 0)
        #expect(f.store.items.map(\.id) == ["registration"])
        f.store.appDidBecomeActive()
        await f.store.settleAutomaticSync()
        #expect(f.engine.syncCallCount == before + 2)
        #expect(f.engine.ordinaryDeleteCallCount == 1)
        #expect(f.store.items.isEmpty)
    }

    @Test(arguments: [false, true])
    func trashRefreshNeverRotatesCredentialsOrRetriesAnUnauthorizedRead(_ rejected: Bool) async throws {
        let f = try await Fixture(["a"])
        defer { f.cleanup() }
        let tokens = try f.store.keychainStore.loadSessionTokens()
        let original = try #require(tokens)
        var replacement = original
        replacement.accessToken = UUID().uuidString
        replacement.refreshToken = UUID().uuidString
        f.engine.sessionRefreshedBySync = replacement
        if rejected { f.engine.syncFailure = .Api(status: 401, message: "Session expired") }
        let before = f.engine.syncCallCount
        let task = try f.start()
        await task.value
        let result = try #require(f.store.trashDeletion)
        #expect(result.deleted == 1)
        #expect(result.refreshFailed == rejected)
        #expect(f.engine.trashEvents == [.read("a"), .write("a")])
        #expect(f.engine.trashSyncEpochs == [0])
        #expect(f.engine.syncCallCount == before + 1)
        let storedIntact = try f.store.keychainStore.loadSessionTokens() == original
        let engineIntact = try f.engine.exportSessionForKeystore() == original
        #expect(storedIntact)
        #expect(engineIntact)
        f.engine.syncFailure = nil
        _ = try await f.store.sync()
        let rotatedOnRegularSync = try f.store.keychainStore.loadSessionTokens() == replacement
        #expect(rotatedOnRegularSync)
        #expect(f.engine.trashSyncEpochs == [0])
        #expect(f.engine.syncCallCount == before + 2)
        #expect(f.engine.trashWriteIDs == ["a"])
    }

    @Test(arguments: [FfiTrashOutcome.stopped, .skipped, .unknown, .deleted])
    func trashRefreshLeavesAnAbandonedRegistrationForNormalSync(_ outcome: FfiTrashOutcome) async throws {
        let suite = "io.damao.realcoffee.trash.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try await Fixture(["a"], userDefaults: defaults)
        defer { f.cleanup() }
        try await stageAbandonedRegistration(f)
        f.engine.trashOutcomes["a"] = outcome
        let task = try f.start()
        await task.value
        #expect(f.store.trashDeletion?.refreshFailed == false)
        #expect(f.store.items.map(\.id) == ["registration"])
        #expect(f.engine.storedItems.contains { $0.id == "registration" })
        let visible = f.store.withoutQuarantinedPasskeys(f.store.items)
        #expect(visible.first?.login?.fido2Credentials.isEmpty == true)
        try await f.store.refreshTrash()
        #expect(f.engine.storedItems.contains { $0.id == "registration" })
        _ = try await f.store.sync()
        #expect(f.store.items.isEmpty)
        #expect(!f.engine.storedItems.contains { $0.id == "registration" })
    }

    @Test(arguments: [true, false])
    func singleFailureExpiresWithItsResultOrSession(_ dismiss: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.model.bindNavigation(to: f.store)
        f.select(["a"])
        f.engine.trashOutcomes = ["a": .failed]
        await f.model.deletePermanently(id: "a", store: f.store)
        let result = try #require(f.store.trashDeletion)
        #expect(result.failed == 1)
        #expect(f.model.errorMessage != nil)
        if dismiss {
            f.store.dismissTrashDeletion(result)
        } else {
            try await f.signIn("replacement@example.invalid")
            f.model.bindNavigation(to: f.store)
        }
        #expect(f.store.trashDeletion == nil)
        #expect(f.model.errorMessage == nil)
    }

    @Test(arguments: [true, false])
    func anUnprocessedSingleItemRestoresSelectionWithoutASecondError(_ stopped: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a"])
        let outcome: FfiTrashOutcome = stopped ? .stopped : .skipped
        f.engine.trashOutcomes = ["a": outcome]
        await f.model.deletePermanently(id: "a", store: f.store)
        let result = try #require(f.store.trashDeletion)
        #expect(result.skipped == (stopped ? 0 : 1))
        #expect(result.unprocessed == (stopped ? 1 : 0))
        #expect(f.model.selectedItemId == "a")
        #expect(f.model.errorMessage == nil)
        #expect(f.engine.trashWriteIDs.isEmpty)
    }

    @Test
    func lateWriteResultsCannotAppearInAnotherAccount() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        f.engine.trashWriteGate = gate
        f.engine.trashOutcomes = ["a": .unknown]
        let task = try f.start()
        try await gate.waitUntilEntered()
        let previous = try #require(f.store.trashDeletion)
        let before = f.engine.syncCallCount
        try await f.signIn("replacement@example.invalid")
        #expect(f.store.trashDeletion == nil)
        #expect(!f.store.isDeletingTrash)
        #expect(f.store.canDeleteTrash)
        #expect(f.menu.isAvailable)
        gate.open()
        await task.value
        #expect(f.engine.trashEvents == [.read("a"), .write("a")])
        #expect(f.engine.syncCallCount == before)
        #expect(f.store.trashDeletion == nil)
        #expect(!f.store.isDeletingTrash)
        f.engine.trashOutcomes = [:]
        let next = try f.start()
        await next.value
        f.store.dismissTrashDeletion(previous)
        #expect(f.store.trashDeletion?.deleted == 3)
    }

    enum Interruption: CaseIterable, Sendable {
        case lock, signOut, replace, taskCancel
    }

    @Test(arguments: Interruption.allCases)
    func aWaitingReadCannotAuthorizeAWriteAfterInterruption(_ reason: Interruption) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        f.engine.trashReadGate = gate
        let task = try f.start()
        try await gate.waitUntilEntered()
        switch reason {
        case .lock:
            try await f.store.lock()
            try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        case .signOut:
            try await f.store.signOut()
        case .replace:
            try await f.signIn("replacement@example.invalid")
        case .taskCancel:
            task.cancel()
        }
        gate.open()
        await task.value
        #expect(f.engine.trashEvents == [.read("a")])
        #expect(!f.store.isDeletingTrash)
        if reason == .taskCancel {
            #expect(f.store.trashDeletion?.unprocessed == 3)
        } else {
            #expect(f.store.trashDeletion == nil)
        }
    }

    @Test(arguments: [false, true])
    func uncertainOrUnauthorizedResultsStopTheBatchWithoutReplaying(_ unknown: Bool) async throws {
        let f = try await Fixture(["a", "b", "c", "d", "e"])
        defer { f.cleanup() }
        f.engine.trashOutcomes = ["b": .skipped, "c": .failed, "d": unknown ? .unknown : .unauthorized]
        f.engine.syncFailure = .Network(message: "Synthetic refresh failure")
        let before = f.engine.syncCallCount
        let task = try f.start()
        await task.value
        let progress = try #require(f.store.trashDeletion)
        #expect(f.engine.trashReadIDs == ["a", "b", "c", "d"])
        let writes = unknown ? ["a", "c", "d"] : ["a", "c"]
        #expect(f.engine.trashWriteIDs == writes)
        #expect(progress.deleted == 1)
        #expect(progress.skipped == 1)
        #expect(progress.failed == (unknown ? 1 : 2))
        #expect(progress.unknown == (unknown ? 1 : 0))
        #expect(progress.unprocessed == 1)
        #expect(progress.refreshFailed)
        #expect(f.engine.syncCallCount == before + 1)
        #expect(f.store.deletedItems.map(\.id) == ["b", "c", "d", "e"])
    }

    @Test(arguments: [false, true])
    func eachMoveRefreshesOnceAndFirstDeletionUsesServerDates(_ multiple: Bool) async throws {
        let f = try await Fixture([])
        defer { f.cleanup() }
        let ids = multiple ? ["a", "b"] : ["a"]
        let revision = "2026-12-06T00:00:00.123Z"
        let deletion = "2026-12-06T00:00:00.456Z"
        for id in ids {
            f.engine.storedItems.append(TestFixtures.login(
                id: id, name: "Row \(id)", revisionDate: "2026-12-01T00:00:00Z"
            ))
            f.engine.serverTrashDates[id] = (revision, deletion)
        }
        try f.store.reloadItemsFromSharedStorage()
        f.model.selectedSection = .allItems
        f.select(Set(ids))
        let before = f.engine.syncCallCount
        if multiple {
            let target = try #require(f.menu.batchTarget())
            f.menu.perform(.trash, on: target)
        } else {
            let target = try #require(f.menu.target(id: "a"))
            f.menu.perform(.trash, on: target)
        }
        let move = try #require(f.state.pending)
        await f.menu.confirm(move)?.value
        #expect(f.engine.syncCallCount == before + 1)
        #expect(f.store.deletedItems.map(\.id) == ids)
        for item in f.store.deletedItems {
            #expect(item.revisionDate == revision)
            #expect(item.deletedDate == deletion)
        }
        f.model.selectedSection = .trash
        if multiple {
            let task = try f.start()
            await task.value
        } else {
            let target = try #require(f.menu.target(id: "a"))
            f.menu.perform(.delete, on: target)
            let prompt = try #require(f.state.pending)
            await f.menu.confirm(prompt)?.value
        }
        #expect(f.engine.trashReadIDs == ids)
        #expect(f.engine.trashWriteIDs == ids)
        #expect(f.engine.syncCallCount == before + 2)
        #expect(f.store.deletedItems.isEmpty)
    }

    @Test
    func failedMoveRefreshKeepsLocalEstimatesIneligibleUntilSynced() async throws {
        let f = try await Fixture([])
        defer { f.cleanup() }
        f.engine.storedItems = [TestFixtures.login(
            id: "a", name: "Row a", revisionDate: "2026-12-01T00:00:00Z"
        )]
        f.engine.serverTrashDates["a"] = ("2026-12-06T00:00:00Z", "2026-12-06T01:00:00Z")
        try f.store.reloadItemsFromSharedStorage()
        f.engine.syncFailure = .Network(message: "Synthetic failure")
        await f.model.softDelete(id: "a", store: f.store)
        #expect(f.store.items.isEmpty)
        #expect(f.store.deletedItems.map(\.id) == ["a"])
        #expect(f.model.errorMessage?.contains("Sync the vault") == true)
        #expect(f.menu.emptyTrashTarget == nil)
        let local = try #require(f.menu.target(id: "a"))
        #expect(!local.permits(.delete))
        f.engine.syncFailure = nil
        f.engine.reportsUnchanged = true
        _ = try await f.store.refreshIfChanged()
        #expect(f.menu.emptyTrashTarget == nil)
        _ = try await f.store.sync()
        f.menu.perform(.delete, on: local)
        #expect(f.state.pending == nil)
        #expect(f.menu.emptyTrashTarget != nil)
        #expect(f.engine.trashEvents.isEmpty)
    }

    @Test
    func duplicateOrOverlappingRequestsCannotDeleteTheSameItemTwice() async throws {
        let f = try await Fixture(["a"])
        defer { f.cleanup() }
        let request = try #require(f.menu.emptyTrashTarget)
        let target = try #require(request.items.first)
        let repeated = await f.store.deleteTrashedItems([target, target])
        #expect(repeated == nil)
        let gate = TrashMoveGate()
        f.engine.trashReadGate = gate
        let task = try f.start()
        try await gate.waitUntilEntered()
        let overlapping = await f.store.deleteTrashedItems(request.items)
        #expect(overlapping == nil)
        gate.open()
        await task.value
        #expect(f.engine.trashEvents == [.read("a"), .write("a")])
        #expect(f.store.deletedItems.isEmpty)
    }
}
