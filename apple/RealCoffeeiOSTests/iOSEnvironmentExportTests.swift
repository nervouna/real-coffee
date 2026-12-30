import CoreTransferable
import Foundation
import RealCoffeeKit
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import RealCoffeeiOS

@Suite
@MainActor
struct iOSEnvironmentExportTests {
    private let source = "\u{FEFF}# 茶\r\n\r\nexport HOST = \"e\u{301}\r\n# ${HOST}\" # tail\r\nEMPTY=\r\nHOST='two'  "

    private func signIn(_ harness: iOSTestStoreHarness, email: String = "owner@example.invalid") async throws {
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example", email: email, masterPassword: UUID().uuidString
        )
    }

    private func open(_ harness: iOSTestStoreHarness, protected: Bool = false) async throws -> iOSDetailAccess {
        var item = iOSTestFixtures.secureNote(
            id: "config", name: "Workspace", notes: source,
            fields: [FfiVaultField(name: "Team", fieldType: .hidden, value: "Example", linkedId: nil)]
        )
        item.reprompt = protected ? 1 : nil
        item.revisionDate = "2026-12-20T00:00:00Z"
        harness.engine.storedItems = [item, iOSTestFixtures.secureNote(id: "other", name: "Other", notes: "OTHER=2")]
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        return try select(item.id, in: harness.store, model: model)
    }

    private func select(_ id: String, in store: VaultStore, model: VaultSplitViewModel) throws -> iOSDetailAccess {
        model.openVaultItemId = id
        model.openItemDetail(id: id)
        return try #require(iOSDetailAccess(store: store, splitViewModel: model, itemId: id, showsVaultItem: true))
    }

    private func actions(_ detail: iOSDetailAccess) -> iOSEnvironmentActions? {
        guard case .environment(let note) = detail.notesContent() else { return nil }
        return iOSEnvironmentActions(note: note, access: detail, clipboardBanner: ClipboardBannerController())
    }

    private func confirm(
        _ flow: iOSEnvironmentExport, for actions: iOSEnvironmentActions
    ) throws -> iOSEnvironmentExport.Document {
        let id = try #require(flow.stage(actions))
        #expect(flow.warning == id)
        #expect(flow.document == nil)
        #expect(flow.stage(actions) == nil)
        flow.confirm(id)
        #expect(flow.warning == nil)
        let document = try #require(flow.document)
        #expect(document.request == id)
        return document
    }

    private func checkTransfer(
        _ actions: iOSEnvironmentActions, expected: String, harness: iOSTestStoreHarness
    ) async throws {
        let count = harness.pasteboard.changeCount
        let flow = iOSEnvironmentExport()
        let document = try confirm(flow, for: actions)
        let type = iOSEnvironmentExport.Document.contentType
        #expect(type.preferredFilenameExtension == nil)
        let bytes: Data
        if #available(iOS 18.2, *) {
            bytes = try await document.exported(as: type)
        } else {
            bytes = try document.contents()
        }
        let exact = bytes.elementsEqual(expected.utf8)
        #expect(exact)
        #expect(flow.document != nil)
        let duplicate = (try? document.contents()) != nil
        #expect(!duplicate)
        flow.dismissPicker(document.request)
        #expect(flow.document == nil)
        flow.finish(.success(harness.tempDir.appendingPathComponent(".env.production")), request: document.request)
        #expect(flow.request == nil)
        #expect(!flow.showsFailure)
        #expect(actions.rows().allSatisfy { $0.value == nil })
        #expect(!actions.clipboardBanner.isVisible)
        #expect(harness.pasteboard.changeCount == count)
    }

    @Test
    func filteredExistingNoteAndSavedEditTransferTheEntireExactBodyOnce() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness)
        let first = try #require(actions(detail))
        #expect(first.rows(matching: "EMPTY").map(\.name) == ["EMPTY"])
        try await checkTransfer(first, expected: source, harness: harness)
        let editor = try #require(iOSEnvironmentSource(detail: detail, editing: true))
        defer { editor.close() }
        let changed = source.replacingOccurrences(of: "'two'", with: "'三'")
        let draft = try #require(editor.mode?.draft)
        draft.notes = changed
        let save = try #require(editor.submit(onSaved: nil, dismiss: {}))
        await save.value
        #expect(!first.canExport)
        let edited = try select("config", in: harness.store, model: detail.splitViewModel)
        let next = try #require(actions(edited))
        try await checkTransfer(next, expected: changed, harness: harness)
    }

    @Test
    func onlyActiveCompleteSecureNotesOfferExport() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness)
        let store = harness.store
        let model = detail.splitViewModel
        for body in ["", "# comment\r\n", "K=1\nplain prose", "K='open"] {
            harness.engine.storedItems[0].notes = body
            try store.reloadItemsFromSharedStorage()
            let current = try select("config", in: store, model: model)
            #expect(actions(current) == nil)
        }
        harness.engine.storedItems[0] = iOSTestFixtures.login(id: "config", name: ".env", notes: source)
        try store.reloadItemsFromSharedStorage()
        let login = try select("config", in: store, model: model)
        #expect(actions(login) == nil)
        harness.engine.storedItems[0] = iOSTestFixtures.secureNote(id: "config", name: ".env", notes: source)
        harness.engine.storedItems[0].deletedDate = "2026-12-21T00:00:00Z"
        try store.reloadItemsFromSharedStorage()
        let deleted = try select("config", in: store, model: model)
        let trash = try #require(actions(deleted))
        #expect(!trash.canExport)
        #expect(iOSEnvironmentExport().stage(trash) == nil)
    }

    @Test
    func failedRepromptAndAnExpiredWarningCannotAuthorizeExport() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, protected: true)
        let item = try #require(detail.item)
        let model = detail.splitViewModel
        #expect(actions(detail) == nil)
        model.repromptPassword = UUID().uuidString
        let rejected = await model.submitRepromptPassword(for: item, store: harness.store)
        #expect(!rejected)
        #expect(actions(detail) == nil)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let approved = await model.submitRepromptPassword(for: item, store: harness.store)
        try #require(approved)
        let verified = try #require(actions(detail))
        try await checkTransfer(verified, expected: source, harness: harness)
        let flow = iOSEnvironmentExport()
        let warning = try #require(flow.stage(verified))
        model.endDetailReveal()
        flow.confirm(warning)
        #expect(flow.request == nil)
        #expect(flow.document == nil)
        #expect(flow.stage(verified) == nil)
    }

    enum Interruption: CaseIterable, Sendable {
        case lockAndUnlock, switchAccount, replaceStore, selection, navigation, reprompt
        case replacement, metadata, removeAndRecreate, trash, invalidate, draft, close
    }

    @Test(arguments: Interruption.allCases)
    func deferredProviderCannotTakeBytesAfterInvalidation(_ interruption: Interruption) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, protected: interruption == .reprompt)
        let store = harness.store
        let model = detail.splitViewModel
        let item = try #require(detail.item)
        if interruption == .reprompt {
            model.repromptPassword = harness.engine.expectedMasterPassword
            let accepted = await model.submitRepromptPassword(for: item, store: store)
            try #require(accepted)
        }
        let original = try #require(actions(detail))
        let flow = iOSEnvironmentExport()
        let document = try confirm(flow, for: original)
        switch interruption {
        case .lockAndUnlock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .switchAccount:
            try await store.signOut()
            harness.engine.storedItems = [item]
            try await signIn(harness, email: "other@example.invalid")
        case .replaceStore:
            let other = iOSTestStoreHarness.make()
            defer { other.cleanup() }
            other.engine.storedItems = [item]
            try await signIn(other)
            _ = try select(item.id, in: other.store, model: model)
        case .selection:
            model.selectedItemId = "other"
            model.selectedItemId = item.id
        case .navigation:
            model.openVaultItemId = "other"
            model.openVaultItemId = item.id
        case .reprompt:
            model.endDetailReveal()
            model.repromptPassword = harness.engine.expectedMasterPassword
            let accepted = await model.submitRepromptPassword(for: item, store: store)
            try #require(accepted)
        case .replacement:
            harness.engine.storedItems[0].notes = source.precomposedStringWithCanonicalMapping
            try store.reloadItemsFromSharedStorage()
        case .metadata:
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        case .removeAndRecreate:
            harness.engine.storedItems.removeFirst()
            try store.reloadItemsFromSharedStorage()
            harness.engine.storedItems.insert(item, at: 0)
            try store.reloadItemsFromSharedStorage()
        case .trash:
            harness.engine.storedItems[0].deletedDate = "2026-12-21T00:00:00Z"
            try store.reloadItemsFromSharedStorage()
        case .invalidate:
            original.note.invalidate()
        case .draft:
            model.presentedEditorMode = .create(.secureNote)
        case .close:
            flow.close()
        }
        let count = harness.pasteboard.changeCount
        let transferred = (try? document.contents()) != nil
        #expect(!transferred)
        #expect(flow.request == nil)
        flow.finish(.failure(CocoaError(.fileWriteNoPermission)), request: document.request)
        #expect(!flow.showsFailure)
        #expect(harness.pasteboard.changeCount == count)
    }

    @Test
    func dismissalAndStaleCallbacksNeverReviveOrConsumeAnotherRequest() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness)
        let original = try #require(actions(detail))
        let count = harness.pasteboard.changeCount
        let flow = iOSEnvironmentExport()
        let first = try #require(flow.stage(original))
        await flow.dismissWarning(first).value
        flow.confirm(first)
        #expect(flow.request == nil)
        let second = try #require(flow.stage(original))
        flow.confirm(first)
        await flow.dismissWarning(first).value
        #expect(flow.warning == second)
        #expect(flow.document == nil)
        flow.confirm(second)
        let old = try #require(flow.document)
        flow.dismissPicker(second)
        let dismissed = (try? old.contents()) != nil
        #expect(!dismissed)
        flow.cancel(second)
        #expect(flow.request == nil)
        let prior = try confirm(flow, for: original)
        _ = try prior.contents()
        let other = try select("other", in: harness.store, model: detail.splitViewModel)
        flow.finish(.failure(CocoaError(.fileWriteNoPermission)), request: prior.request)
        #expect(!flow.showsFailure)
        let next = try #require(actions(other))
        let current = try confirm(flow, for: next)
        flow.cancel(second)
        flow.dismissPicker(prior.request)
        flow.finish(.success(harness.tempDir), request: prior.request)
        let stale = (try? old.contents()) != nil
        #expect(!stale)
        #expect(flow.document?.request == current.request)
        let exact = try current.contents().elementsEqual("OTHER=2".utf8)
        #expect(exact)
        flow.cancel(current.request)
        #expect(flow.request == nil)
        #expect(!flow.showsFailure)
        #expect(harness.pasteboard.changeCount == count)
    }

    @Test(arguments: [true, false])
    func onlyExplicitConfirmationSurvivesAlertDismissal(dismissFirst: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness)
        let active = try #require(actions(detail))
        let flow = iOSEnvironmentExport()
        let cancelled = try #require(flow.stage(active))
        let stale = flow.dismissWarning(cancelled)
        flow.cancel(cancelled)
        flow.confirm(cancelled)
        #expect(flow.document == nil)
        let id = try #require(flow.stage(active))
        let dismissal = dismissFirst ? flow.dismissWarning(id) : nil
        flow.confirm(id)
        await (dismissal ?? flow.dismissWarning(id)).value
        await stale.value
        #expect(flow.document?.request == id)
        flow.close()
    }

    @Test
    func cancelledTaskAndReleasedDetailCannotSupplyDeferredData() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness)
        let active = try #require(actions(detail))
        let flow = iOSEnvironmentExport()
        let document = try confirm(flow, for: active)
        let transfer = Task { @MainActor in
            (try? document.contents()) != nil
        }
        transfer.cancel()
        let sent = await transfer.value
        #expect(!sent)
        #expect(flow.request == nil)
        let retained = try confirm(iOSEnvironmentExport(), for: active)
        let leaked = (try? retained.contents()) != nil
        #expect(!leaked)
    }

    @Test
    func providerCancellationAndFailureRetireTheTransferWithoutRetainingErrors() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let original = try await open(harness)
        let active = try #require(actions(original))
        let count = harness.pasteboard.changeCount
        let flow = iOSEnvironmentExport()
        let cancelled = try confirm(flow, for: active)
        flow.dismissPicker(cancelled.request)
        flow.finish(.failure(CocoaError(.userCancelled)), request: cancelled.request)
        #expect(!flow.showsFailure)
        #expect(flow.request == nil)
        let failed = try confirm(flow, for: active)
        _ = try failed.contents()
        flow.dismissPicker(failed.request)
        let error = NSError(domain: "synthetic-provider", code: 1, userInfo: [NSLocalizedDescriptionKey: source])
        flow.finish(.failure(error), request: failed.request)
        #expect(flow.showsFailure)
        #expect(flow.request == nil)
        let duplicate = (try? failed.contents()) != nil
        #expect(!duplicate)
        flow.close()
        let retry = try confirm(flow, for: active)
        let exact = try retry.contents().elementsEqual(source.utf8)
        #expect(exact)
        flow.cancel(retry.request)
        #expect(harness.pasteboard.changeCount == count)
    }
}
