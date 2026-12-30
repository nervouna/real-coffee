import Foundation
import os
import RealCoffeeKit
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import RealCoffeeiOS

@Suite(.serialized)
@MainActor
struct iOSEnvironmentImportTests {
    private let document = "\u{FEFF}# 茶\r\nexport HOST=\"雪☕\"\r\nURL='${HOST}'\r\nHOST=two  "

    private func signIn(_ harness: iOSTestStoreHarness, email: String = "test@example.invalid") async throws {
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example", email: email, masterPassword: UUID().uuidString
        )
    }

    private func provider(_ data: Data?, type: UTType = .utf8PlainText) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { completion in
            if let data {
                completion(data, nil)
            } else {
                completion(nil, CocoaError(.fileReadNoPermission))
            }
            return nil
        }
        return provider
    }

    @Test
    func importPolicyCountsExactUTF8BytesAndRejectsDamagedOrBinaryInput() {
        let limit = EnvironmentImportPolicy.maximumUTF8Bytes
        #expect(limit == 7_439)
        let prefix = "\u{FEFF}KEY=\t雪☕e\u{301}\r\nOTHER="
        let full = Data((prefix + String(repeating: "A", count: limit - prefix.utf8.count)).utf8)
        let exact = EnvironmentImportPolicy.source(from: full)?.utf8.elementsEqual(full) == true
        #expect(exact)
        for bytes in [
            Data(), Data([0xFF, 0xFE, 0x31, 0]), Data([0xC3]), Data([0x80]),
            Data("KEY=\0".utf8), Data("KEY=\u{1B}".utf8), Data([0x7F]), full + Data([10]),
        ] {
            let rejected = EnvironmentImportPolicy.source(from: bytes) == nil
            #expect(rejected)
        }
    }

    private struct FileAccess: Sendable {
        private let events = OSAllocatedUnfairLock(initialState: [Bool]())

        var calls: [Bool] { events.withLock { $0 } }

        func reader(allowed: Bool = true) -> iOSEnvironmentFileReader {
            iOSEnvironmentFileReader(
                startAccess: { _ in
                    events.withLock { $0.append(true) }
                    return allowed
                },
                stopAccess: { _ in events.withLock { $0.append(false) } }
            )
        }
    }

    @Test(arguments: ["paste", ".env", ".env.local", "visible.txt", "generic.dat"])
    func bothEntryPointsUseOneEditableDraftAndSaveExactBytesOnce(origin: String) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedFolders = [
            FfiVaultFolder(id: "work", name: "Work", creationDate: nil, revisionDate: nil)
        ]
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.selectedFolderId = "work"
        try await signIn(harness)
        let flow = try #require(iOSEnvironmentImport(store: store, model: model))
        defer { flow.close() }
        let draft = flow.mode.draft
        let request = flow.request
        let bytes = Data(document.utf8)
        #expect(iOSEnvironmentImport.isImport(flow.mode))
        #expect(draft.notes.isEmpty)
        #expect(iOSEnvironmentImport(store: store, model: model) == nil)
        if origin == "paste" {
            let task = try #require(flow.paste([provider(bytes)], request: request))
            await task.value
        } else {
            let file = harness.tempDir.appendingPathComponent(origin)
            try bytes.write(to: file)
            let access = FileAccess()
            try #require(flow.chooseFile(request))
            #expect(!flow.chooseFile(request))
            let task = try #require(flow.receive(.success([file]), request: request, reader: access.reader()))
            await task.value
            #expect(access.calls == [true, false])
            let unchanged = try Data(contentsOf: file) == bytes
            #expect(unchanged)
        }
        #expect(flow.paste([provider(bytes)], request: request) == nil)
        #expect(!flow.chooseFile(request))
        let source = try #require(flow.source)
        #expect(source.mode?.draft === draft)
        #expect(model.presentedEditorMode?.draft === draft)
        #expect(draft.cipherType == .secureNote)
        #expect(draft.name == ".env")
        #expect(draft.folderId == "work")
        #expect(source.isEditable)
        let matches = source.text?.utf8.elementsEqual(bytes) == true
        #expect(matches)
        #expect(store.items.isEmpty)
        #expect(harness.engine.storedItems.isEmpty)
        #expect(harness.pasteboard.string == nil)
        draft.name = "Project"
        draft.folderId = nil
        var completions = 0
        let save = try #require(source.submit(onSaved: { _ in
            completions += 1
            flow.close()
        }, dismiss: {}))
        #expect(source.submit(onSaved: nil, dismiss: {}) == nil)
        await save.value
        #expect(completions == 1)
        #expect(source.text == nil)
        #expect(model.presentedEditorMode == nil)
        #expect(harness.engine.storedItems.count == 1)
        let saved = try #require(store.items.first)
        #expect(saved.name == "Project")
        #expect(saved.folderId == nil)
        #expect(saved.cipherType == .secureNote)
        #expect(saved.fields.isEmpty)
        let exact = saved.notes?.utf8.elementsEqual(bytes) == true
        #expect(exact)
        model.openVaultItemId = saved.id
        model.openItemDetail(id: saved.id)
        let detail = try #require(iOSDetailAccess(store: store, splitViewModel: model, item: saved, showsVaultItem: true))
        guard case .environment(let note) = detail.notesContent() else {
            Issue.record("Expected a structured Secure Note")
            return
        }
        #expect(note.rows.count == 3)
        #expect(note.rows.allSatisfy { $0.value == nil })
        let actions = iOSEnvironmentActions(note: note, access: detail, clipboardBanner: ClipboardBannerController())
        let export = iOSEnvironmentExport()
        let warning = try #require(export.stage(actions))
        export.confirm(warning)
        let transfer = try #require(export.document)
        let matchesImport = try transfer.contents() == bytes
        #expect(matchesImport)
        export.cancel(warning)
        #expect(export.request == nil)
        #expect(harness.pasteboard.string == nil)
    }

    @Test(arguments: [false, true])
    func malformedSourceCanBeCorrectedOrSavedAsOrdinaryText(correct: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let flow = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        defer { flow.close() }
        let broken = "KEY=1\nOTHER='unfinished"
        let load = try #require(flow.paste([provider(Data(broken.utf8))], request: flow.request))
        await load.value
        let source = try #require(flow.source)
        let view = iOSEnvironmentTextView(frame: .zero, textContainer: nil)
        view.attach(to: source)
        await view.highlighting?.value
        #expect(view.notices.text == "Line 2 has an unclosed quote.")
        let expected = correct ? broken + "'" : broken
        if correct {
            view.text = expected
            view.textViewDidChange(view)
            await view.highlighting?.value
            #expect(view.notices.isHidden)
        }
        let save = try #require(source.submit(onSaved: nil) { flow.close() })
        await save.value
        let item = try #require(harness.store.items.first)
        let exact = item.notes?.utf8.elementsEqual(expected.utf8) == true
        #expect(exact)
        #expect(item.cipherType == .secureNote)
        let kind = analyzeDotenv(source: item.notes ?? "").kind
        #expect(kind == (correct ? .complete : .invalid))
    }

    @Test
    func ordinaryFieldInputAndAnExistingDraftKeepTheirOwnPaste() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        #expect(iOSEnvironmentImport(store: store, model: model) == nil)
        try await signIn(harness)
        let mode = ItemEditorMode.create(.secureNote)
        #expect(!iOSEnvironmentImport.isImport(mode))
        model.presentedEditorMode = mode
        let source = iOSEnvironmentSource(store: store, mode: mode)
        defer { source.close() }
        let input = iOSEnvironmentTextView(frame: .zero, textContainer: nil)
        input.attach(to: source)
        input.text = document
        input.textViewDidChange(input)
        #expect(iOSEnvironmentImport(store: store, model: model) == nil)
        #expect(model.presentedEditorMode?.draft === mode.draft)
        let exact = source.text?.utf8.elementsEqual(document.utf8) == true
        #expect(exact)
        #expect(harness.engine.storedItems.isEmpty)
        model.presentedEditorMode = nil
        model.isNewFolderSheetPresented = true
        #expect(iOSEnvironmentImport(store: store, model: model) == nil)
        model.isNewFolderSheetPresented = false
        try await store.lock()
        #expect(iOSEnvironmentImport(store: store, model: model) == nil)
    }

    @Test
    func pickerCancellationAndPasteFailuresCanRetryWithoutLeakingOrSaving() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let flow = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        defer { flow.close() }
        let request = flow.request
        let file = harness.tempDir.appendingPathComponent("private-name")
        let access = FileAccess()
        try #require(flow.chooseFile(request))
        flow.cancelPicker(request)
        #expect(flow.failure == nil)
        #expect(flow.request != request)
        try #require(flow.chooseFile(flow.request))
        #expect(flow.receive(.success([file]), request: request, reader: access.reader()) == nil)
        flow.cancelPicker(request)
        #expect(flow.receive(.success([file, file]), request: flow.request, reader: access.reader()) == nil)
        #expect(flow.failure == .single)
        #expect(access.calls.isEmpty)
        try #require(flow.chooseFile(flow.request))
        let error = NSError(domain: "private-provider", code: 1, userInfo: [NSLocalizedDescriptionKey: document])
        #expect(flow.receive(.failure(error), request: flow.request) == nil)
        #expect(flow.failure == .file)
        let pasted = provider(Data(document.utf8))
        #expect(flow.paste([], request: flow.request) == nil)
        #expect(flow.failure == .paste)
        #expect(flow.paste([pasted, pasted], request: flow.request) == nil)
        #expect(flow.failure == .single)
        let unsupported = provider(Data(document.utf8), type: .data)
        #expect(flow.paste([unsupported], request: flow.request) == nil)
        #expect(flow.failure == .paste)
        let denied = try #require(flow.paste([provider(nil)], request: flow.request))
        await denied.value
        #expect(flow.failure == .paste)
        let bad = try #require(flow.paste([provider(Data([0xFF]))], request: flow.request))
        await bad.value
        #expect(flow.failure == .text)
        let large = Data(repeating: 65, count: EnvironmentImportPolicy.maximumUTF8Bytes + 1)
        let oversized = try #require(flow.paste([provider(large)], request: flow.request))
        await oversized.value
        #expect(flow.failure == .size)
        #expect(flow.source == nil)
        #expect(flow.mode.draft.notes.isEmpty)
        #expect(harness.engine.storedItems.isEmpty)
        let plainText = provider(Data("KEY=example\n".utf8), type: .plainText)
        let retry = try #require(flow.paste([plainText], request: flow.request))
        await retry.value
        let source = try #require(flow.source)
        let finalNewline = source.text?.utf8.elementsEqual("KEY=example\n".utf8) == true
        #expect(finalNewline)
        flow.close()
        #expect(source.text == nil)
        #expect(flow.mode.draft.notes.isEmpty)
        #expect(harness.engine.storedItems.isEmpty)
    }

    @Test
    func coordinatedFilesRejectUnreadableBinaryAndOversizeSourcesWithoutTruncating() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let flow = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        defer { flow.close() }
        let folder = harness.tempDir.appendingPathComponent("folder", isDirectory: false)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = harness.tempDir.appendingPathComponent(".env")
        let limit = EnvironmentImportPolicy.maximumUTF8Bytes
        let full = Data(("K=" + String(repeating: "A", count: limit - 2)).utf8)
        let oversized = full + Data([10])

        for address in ["https://example.invalid/.env", "file://example.invalid/.env", "file:///a%2fb"] {
            let url = try #require(URL(string: address))
            let access = FileAccess()
            try #require(flow.chooseFile(flow.request))
            let reader = access.reader(allowed: false)
            let task = try #require(flow.receive(.success([url]), request: flow.request, reader: reader))
            await task.value
            #expect(access.calls.isEmpty)
            #expect(flow.failure == .file)
        }

        func select(_ url: URL, allowed: Bool = true) async throws {
            let access = FileAccess()
            let request = flow.request
            try #require(flow.chooseFile(request))
            let reader = access.reader(allowed: allowed)
            let task = try #require(flow.receive(.success([url]), request: request, reader: reader))
            await task.value
            #expect(access.calls == (allowed ? [true, false] : [true]))
        }

        try await select(file, allowed: false)
        #expect(flow.failure == .file)
        try await select(file)
        #expect(flow.failure == .file)
        try await select(folder)
        #expect(flow.failure == .file)
        for bytes in [Data([0xFF]), Data("A=\0B".utf8), oversized] {
            try bytes.write(to: file)
            try await select(file)
            #expect(flow.failure == (bytes.count > limit ? .size : .text))
            #expect(flow.source == nil)
            #expect(flow.mode.draft.notes.isEmpty)
            let unchanged = try Data(contentsOf: file) == bytes
            #expect(unchanged)
        }
        try full.write(to: file)
        try await select(file)
        let complete = flow.source?.text?.utf8.elementsEqual(full) == true
        #expect(complete)
        flow.close()
        let unchanged = try Data(contentsOf: file) == full
        #expect(unchanged)
        #expect(model.presentedEditorMode == nil)
        #expect(harness.engine.storedItems.isEmpty)
    }

    private actor DelayedRead {
        private var response: CheckedContinuation<Data, Never>?
        private var started: CheckedContinuation<Void, Never>?

        func waitUntilReading() async {
            if response != nil { return }
            await withCheckedContinuation { started = $0 }
        }

        func load() async -> Data {
            await withCheckedContinuation {
                response = $0
                started?.resume()
                started = nil
            }
        }

        func finish(_ bytes: Data) {
            response?.resume(returning: bytes)
            response = nil
        }
    }

    @Test(arguments: [false, true])
    func delayedReadDoesNotFollowAChangedOrRemovedFolder(removed: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedFolders = [
            FfiVaultFolder(id: "first", name: "First", creationDate: nil, revisionDate: nil),
            FfiVaultFolder(id: "other", name: "Other", creationDate: nil, revisionDate: nil),
        ]
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.selectedFolderId = "first"
        let flow = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        defer { flow.close() }
        let delayed = DelayedRead()
        let access = FileAccess()
        var reader = access.reader()
        reader.readData = { _ in await delayed.load() }
        let file = harness.tempDir.appendingPathComponent(".env")
        try #require(flow.chooseFile(flow.request))
        let task = try #require(flow.receive(.success([file]), request: flow.request, reader: reader))
        await delayed.waitUntilReading()
        if removed {
            harness.engine.storedFolders.removeFirst()
            try await harness.store.sync()
        } else {
            model.selectedFolderId = "other"
        }
        await delayed.finish(Data(document.utf8))
        await task.value
        #expect(access.calls == [true, false])
        let source = try #require(flow.source)
        let draft = try #require(source.mode?.draft)
        #expect(draft.folderId == nil)
        #expect(iOSItemEditorSheet.makeViewModel(mode: flow.mode, initialFolderId: "other").folderId == nil)
        #expect(harness.engine.storedItems.isEmpty)
    }

    @Test
    func staleSheetDismissalLeavesAnotherDraftAlone() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let flow = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        let presentation = flow.presentation
        #expect(presentation.wrappedValue?.draft === flow.mode.draft)
        model.presentedEditorMode = nil
        let newer = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        defer { newer.close() }
        #expect(newer.mode.id != flow.mode.id)
        #expect(presentation.wrappedValue == nil)
        presentation.wrappedValue = nil
        #expect(newer.isCurrent)
        #expect(model.presentedEditorMode?.draft === newer.mode.draft)
        newer.presentation.wrappedValue = nil
        #expect(!newer.isCurrent)
        #expect(model.presentedEditorMode == nil)
        #expect(harness.engine.storedItems.isEmpty)
    }

    @Test
    func queuedFileSelectionCannotReadAfterDismissalOrAnotherSession() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let file = harness.tempDir.appendingPathComponent(".env")
        let access = FileAccess()
        let first = try #require(iOSEnvironmentImport(store: store, model: model))
        try #require(first.chooseFile(first.request))
        let task = try #require(first.receive(.success([file]), request: first.request, reader: access.reader()))
        model.presentedEditorMode = nil
        await task.value
        #expect(first.source == nil)
        let second = try #require(iOSEnvironmentImport(store: store, model: model))
        try #require(second.chooseFile(second.request))
        try await signIn(harness, email: "second@example.invalid")
        #expect(second.receive(.success([file]), request: second.request, reader: access.reader()) == nil)
        #expect(second.paste([provider(Data(document.utf8))], request: second.request) == nil)
        #expect(access.calls.isEmpty)
        #expect(second.source == nil)
        #expect(model.presentedEditorMode == nil)
        #expect(harness.engine.storedItems.isEmpty)
    }

    enum Interruption: Sendable, CaseIterable {
        case cancel, dismiss, lockAndUnlock, signOut, replaceSession, newDraft, closedDraft, newerImport
    }

    @Test(arguments: Interruption.allCases)
    func delayedReadCannotCrossDraftOrSessionBoundaries(_ interruption: Interruption) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let flow = try #require(iOSEnvironmentImport(store: store, model: model))
        defer { flow.close() }
        let request = flow.request
        let file = harness.tempDir.appendingPathComponent(".env.local")
        let delayed = DelayedRead()
        let access = FileAccess()
        var reader = access.reader()
        reader.readData = { _ in await delayed.load() }
        try #require(flow.chooseFile(request))
        let task = try #require(flow.receive(.success([file]), request: request, reader: reader))
        await delayed.waitUntilReading()
        #expect(access.calls == [true])
        var replacement: ItemEditorMode?
        var next: iOSEnvironmentImport?
        defer { next?.close() }
        switch interruption {
        case .cancel:
            flow.close()
        case .dismiss:
            model.presentedEditorMode = nil
        case .lockAndUnlock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .signOut:
            try await store.signOut()
        case .replaceSession:
            try await signIn(harness, email: "other@example.invalid")
        case .newDraft, .closedDraft:
            let other = ItemEditorMode.create(.secureNote)
            other.draft.notes = "NEW=untouched"
            model.presentedEditorMode = other
            if interruption == .closedDraft {
                model.presentedEditorMode = nil
            } else {
                replacement = other
            }
        case .newerImport:
            flow.close()
            let current = try #require(iOSEnvironmentImport(store: store, model: model))
            next = current
            let load = try #require(current.paste([provider(Data("NEW=untouched".utf8))], request: current.request))
            await load.value
            replacement = current.mode
        }
        await delayed.finish(Data(document.utf8))
        await task.value
        #expect(access.calls == [true, false])
        #expect(flow.source == nil)
        #expect(flow.mode.draft.notes.isEmpty)
        #expect(!flow.isCurrent)
        #expect(model.presentedEditorMode?.draft === replacement?.draft)
        if let replacement {
            let untouched = replacement.draft.notes == "NEW=untouched"
            #expect(untouched)
        }
        #expect(harness.engine.storedItems.isEmpty)
        #expect(harness.pasteboard.string == nil)
    }

    @Test
    func latePasteCannotReplaceANewerRequestInTheSameSheet() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let flow = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        defer { flow.close() }
        let first = flow.request
        typealias Reply = @Sendable (Data?, (any Error)?) -> Void
        let (replies, pending) = AsyncStream<Reply>.makeStream()
        let delayed = NSItemProvider()
        delayed.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { reply in
            pending.yield(reply)
            pending.finish()
            return Progress(totalUnitCount: 1)
        }
        let old = try #require(flow.paste([delayed], request: first))
        var iterator = replies.makeAsyncIterator()
        let response = await iterator.next()
        let reply = try #require(response)
        #expect(!flow.chooseFile(first))
        flow.cancelLoad(first)
        #expect(flow.request != first)
        let newer = try #require(flow.paste([provider(Data(document.utf8))], request: flow.request))
        await newer.value
        reply(Data("OLD=obsolete".utf8), nil)
        await old.value
        let unchanged = flow.source?.text?.utf8.elementsEqual(document.utf8) == true
        #expect(unchanged)
        #expect(harness.engine.storedItems.isEmpty)
    }
}
