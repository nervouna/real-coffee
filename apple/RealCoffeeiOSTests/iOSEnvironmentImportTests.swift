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

    enum PickerInterruption: Sendable, CaseIterable {
        case leaveVault, dismiss, cancel, hidden, disconnect, background, moveHost, removeHost, cancelThenDisconnect
    }

    @Test(arguments: PickerInterruption.allCases)
    func obsoletePickerCannotReadInTheSameUnlockedSession(_ interruption: PickerInterruption) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let store = harness.store
        let epoch = store.sessionEpoch
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let input = iOSVaultInput(store: store, model: model, compact: false, search: iOSVariableSearch())
        let flow = try #require(input.beginImport())
        defer { flow.close() }
        let request = flow.request
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let center = interruption == .hidden ? NotificationCenter.default : NotificationCenter()
        let host = iOSImportWindow.Marker()
        defer { iOSImportWindow.dismantleUIView(host, coordinator: ()) }
        host.session = flow
        host.notificationCenter = center
        window.addSubview(host)
        try #require(flow.owner?.window === window)
        try #require(flow.chooseFile(request))
        host.removeFromSuperview()
        try #require(flow.isPicking && flow.isCurrent)
        switch interruption {
        case .leaveVault:
            flow.leaveVault()
        case .dismiss:
            flow.presentation.wrappedValue = nil
        case .cancel:
            flow.cancelPicker(request)
            try #require(flow.chooseFile(flow.request))
        case .cancelThenDisconnect:
            flow.cancelPicker(request)
            center.post(name: UIScene.didDisconnectNotification, object: scene)
            #expect(!flow.chooseFile(flow.request))
        case .hidden:
            window.isHidden = true
            window.isHidden = false
        case .disconnect:
            center.post(name: UIScene.didDisconnectNotification, object: scene)
        case .background:
            center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        case .moveHost:
            let other = UIWindow(windowScene: scene)
            other.addSubview(host)
        case .removeHost:
            iOSImportWindow.dismantleUIView(host, coordinator: ())
        }
        let access = FileAccess()
        let file = harness.tempDir.appendingPathComponent("unread")
        let task = flow.receive(.success([file]), request: request, reader: access.reader())
        await task?.value
        #expect(task == nil)
        #expect(access.calls.isEmpty)
        #expect(store.status == .unlocked && store.sessionEpoch == epoch)
        #expect(flow.source == nil)
        #expect(flow.mode.draft.notes.isEmpty)
        #expect(harness.engine.storedItems.isEmpty)
        if interruption == .cancel {
            #expect(flow.isPicking && flow.isCurrent)
            #expect(model.presentedEditorMode?.draft === flow.mode.draft)
        } else {
            #expect(!flow.isCurrent)
            #expect(model.presentedEditorMode == nil)
        }
    }

    @Test
    func pickerHandoffSurvivesTemporaryCoverAndKeepsTheEditableDraft() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let flow = try #require(iOSEnvironmentImport(store: harness.store, model: model))
        defer { flow.close() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let host = iOSImportWindow.Marker()
        defer { iOSImportWindow.dismantleUIView(host, coordinator: ()) }
        host.session = flow
        window.addSubview(host)
        try #require(flow.owner?.window === window)
        let request = flow.request
        try #require(flow.chooseFile(request))
        host.removeFromSuperview()
        flow.vaultDisappeared()
        flow.chooserDisappeared()
        let other = UIWindow(windowScene: scene)
        other.rootViewController = UIViewController()
        other.isHidden = false
        other.isHidden = true
        #expect(flow.isPicking && flow.isCurrent)
        let file = harness.tempDir.appendingPathComponent("selected")
        let bytes = Data(document.utf8)
        let access = FileAccess()
        var reader = access.reader()
        reader.readData = { _ in bytes }
        let task = try #require(flow.receive(.success([file]), request: request, reader: reader))
        window.addSubview(host)
        await task.value
        #expect(access.calls == [true, false])
        flow.leaveVault()
        window.isHidden = true
        let source = try #require(flow.source)
        #expect(source.isEditable && flow.isCurrent)
        let matches = source.text?.utf8.elementsEqual(bytes) == true
        #expect(matches)
        #expect(model.presentedEditorMode?.draft === flow.mode.draft)
        #expect(harness.engine.storedItems.isEmpty)
    }

    enum Interruption: Sendable, CaseIterable {
        case cancel, dismiss, leaveVault, lockAndUnlock, signOut, replaceSession, newDraft, closedDraft, newerImport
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
        case .leaveVault:
            flow.leaveVault()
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

    @Test(arguments: [true, false])
    func onlyTheReadyVaultRoutesKeyboardPasteAndFind(compact: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let input = iOSVaultInput(store: store, model: model, compact: compact, search: iOSVariableSearch())
        var reads = 0
        func clipboard() -> [NSItemProvider] {
            reads += 1
            return [provider(Data(document.utf8))]
        }
        func blocked(_ owner: iOSVaultInput.Owner) {
            #expect(input.route(.paste, owner: owner) == nil)
            #expect(input.route(.find, owner: owner) == nil)
            #expect(input.paste(owner: owner, read: clipboard) == nil)
        }
        blocked(.inactive)
        blocked(.textInput)
        blocked(.modal)
        model.isNewFolderSheetPresented = true
        blocked(.vault)
        model.isNewFolderSheetPresented = false
        model.presentedEditorMode = .create(.login)
        blocked(.vault)
        model.presentedEditorMode = nil
        #expect(input.route(.find, owner: .vault) == .searchVault)
        #expect(input.route(.paste, owner: .vault) == .importText)
        #expect(reads == 0)
        let flow = try #require(input.paste(owner: .vault, read: clipboard))
        defer { flow.close() }
        let load = try #require(flow.operation)
        blocked(.vault)
        await load.value
        let source = try #require(flow.source)
        let draft = flow.mode.draft
        for nextWidth in [!compact, compact] {
            let next = iOSVaultInput(store: store, model: model, compact: nextWidth, search: iOSVariableSearch())
            #expect(next.paste(owner: .vault, read: clipboard) == nil)
            #expect(next.beginImport() == nil)
            #expect(next.route(.find, owner: .vault) == nil)
            #expect(model.presentedEditorMode?.draft === draft)
            #expect(source.mode?.draft === draft)
        }
        let exact = source.text?.utf8.elementsEqual(document.utf8) == true
        #expect(exact)
        flow.close()
        try await store.lock()
        blocked(.vault)
        try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        blocked(.vault)
        #expect(reads == 1)
        #expect(harness.engine.storedItems.isEmpty)
        #expect(harness.pasteboard.string == nil)
    }

    @Test(arguments: [true, false])
    func responderLeavesNativeInputsAloneAndCancelsOnWindowLoss(hidden: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let input = iOSVaultInput(store: harness.store, model: model, compact: false, search: iOSVariableSearch())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let host = UIViewController()
        let responder = iOSVaultResponder()
        let paste = #selector(UIResponderStandardEditActions.paste(_:))
        let find = #selector(UIResponderStandardEditActions.find(_:))
        let synthetic = provider(Data(document.utf8))
        var reads = 0
        var searches = 0
        var session: iOSEnvironmentImport?
        defer { session?.close() }
        responder.actions = iOSVaultInteractions(
            input: input, isActive: { true }, present: { session = $0 }, showSearch: { searches += 1 },
            highlight: { _ in }, readPasteboard: {
                reads += 1
                return [synthetic]
            }
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        responder.frame = host.view.bounds
        host.view.addSubview(responder)
        try #require(responder.isFirstResponder)
        #expect(responder.canPerformAction(paste, withSender: nil))
        #expect(responder.canPerformAction(find, withSender: nil))
        let shortcuts = try #require(responder.keyCommands)
        #expect(shortcuts.contains { $0.input == "v" && $0.modifierFlags == .command && $0.action == paste })
        #expect(shortcuts.contains { $0.input == "f" && $0.modifierFlags == .command && $0.action == find })
        responder.find(nil)
        #expect(searches == 1)
        let fields: [UIView] = [UITextField(), UISearchTextField(), UITextView()]
        for field in fields {
            field.frame = CGRect(x: 0, y: 0, width: 180, height: 48)
            host.view.addSubview(field)
            try #require(field.becomeFirstResponder())
            responder.updateFocus()
            #expect(field.isFirstResponder)
            #expect(responder.keyCommands == nil)
            #expect(!responder.canPerformAction(paste, withSender: nil))
            #expect(!responder.canPerformAction(find, withSender: nil))
            responder.paste(nil)
            responder.find(nil)
            field.resignFirstResponder()
            field.removeFromSuperview()
            responder.updateFocus()
        }
        #expect(searches == 1)
        #expect(reads == 0)
        #expect(session == nil)
        responder.paste(nil)
        let flow = try #require(session)
        let task = try #require(flow.operation)
        #expect(responder.keyCommands == nil)
        responder.paste(nil)
        #expect(reads == 1)
        if hidden {
            window.isHidden = true
        } else {
            responder.removeFromSuperview()
        }
        #expect(!flow.isCurrent)
        #expect(model.presentedEditorMode == nil)
        await task.value
        #expect(flow.source == nil)
        #expect(harness.engine.storedItems.isEmpty)
    }

    private func fileProvider(_ file: URL?, type: UTType = .data) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = ".env.local"
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { reply in
            if let file {
                reply(file, false, nil)
            } else {
                reply(nil, false, CocoaError(.fileReadNoPermission))
            }
            return nil
        }
        return provider
    }

    enum Origin: Sendable, CaseIterable {
        case existing, paste, picker, drop
    }

    @Test(arguments: [true, false], Origin.allCases)
    func bothVaultCategoriesRoundTripTheDesktopDocumentThroughTheMobileEditor(
        compact: Bool, origin: Origin
    ) async throws {
        let text = "\u{FEFF}# header\r\n\r\nexport KEY = \"茶\r\n${HOST}\" # tail\r\nEMPTY=\r\nKEY='e\u{301}#='"
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        if origin == .existing {
            harness.engine.storedItems = [iOSTestFixtures.secureNote(id: "old", name: "Project", notes: text)]
        }
        try await signIn(harness)
        model.hidesEmptyCategories = false
        model.selectVaultSection(.environments, store: store)
        let bytes = Data(text.utf8)
        let file = harness.tempDir.appendingPathComponent(".env.local")
        if origin != .existing {
            #expect(model.filteredItems(in: store).isEmpty)
            let input = iOSVaultInput(store: store, model: model, compact: compact, search: iOSVariableSearch())
            let session: iOSEnvironmentImport
            if origin == .paste {
                let pasted = provider(bytes)
                session = try #require(input.paste(owner: .vault) { [pasted] })
            } else {
                try bytes.write(to: file)
                if origin == .picker {
                    session = try #require(input.beginImport())
                    try #require(session.chooseFile(session.request))
                    let reader = FileAccess().reader()
                    try #require(session.receive(.success([file]), request: session.request, reader: reader) != nil)
                } else {
                    session = try #require(input.drop([fileProvider(file)], owner: .vault))
                }
            }
            defer { session.close() }
            let load = try #require(session.operation)
            await load.value
            let source = try #require(session.source)
            session.mode.draft.name = "Project"
            #expect(model.count(for: .environments, in: store) == 0)
            let save = try #require(source.submit(onSaved: { saved in
                session.close()
                model.selectSavedVaultItem(saved, compact: compact, store: store)
            }, dismiss: {}))
            await save.value
            #expect(model.selectedItemId == store.items.first?.id)
            #expect(model.compactVaultPath.isEmpty == compact)
        }
        #expect(harness.engine.storedItems.count == 1)
        let id = try #require(store.items.first?.id)
        try await store.sync()

        func open(_ section: VaultSidebarSection) throws -> iOSEnvironmentActions {
            model.selectVaultSection(section, store: store)
            let displayed = model.filteredItems(in: store)
            #expect(displayed.map(\.id) == [id])
            #expect(model.count(for: .secureNotes, in: store) == 1)
            #expect(model.count(for: .environments, in: store) == 1)
            let list = iOSVaultNavigation(store: store, model: model, displayed: displayed)
            if compact {
                list.compactPath.wrappedValue = [id]
            } else {
                list.selection.wrappedValue = id
            }
            model.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
            let detail = try #require(iOSDetailAccess(
                store: store, splitViewModel: model, itemId: id, showsVaultItem: true
            ))
            guard case .environment(let note) = detail.notesContent() else { throw POSIXError(.EINVAL) }
            return iOSEnvironmentActions(note: note, access: detail, clipboardBanner: ClipboardBannerController())
        }

        func verify(_ expected: String, in section: VaultSidebarSection) throws -> iOSEnvironmentActions {
            let before = harness.engine.localChangeCount()
            let exact = store.publishedItem(for: id)?.notes?.utf8.elementsEqual(expected.utf8) == true
            #expect(exact)
            let actions = try open(section)
            #expect(actions.rows().map(\.id) == [3, 5, 6])
            #expect(actions.rows().allSatisfy { $0.value == nil })
            let matches = actions.rows(matching: "key")
            #expect(matches.map(\.id) == [3, 6])
            let last = try #require(matches.last)
            let menu = actions.handlers(for: last)
            menu.toggleReveal?()
            let revealed = actions.rows().filter { $0.value != nil }.map(\.id)
            #expect(revealed == [6])
            menu.copy()
            let copied = harness.pasteboard.string == "e\u{301}#="
            #expect(copied)
            actions.clipboardBanner.clearClipboardNow(store: store)
            let flow = iOSEnvironmentExport()
            let request = try #require(flow.stage(actions))
            flow.confirm(request)
            let document = try #require(flow.document)
            let transferred = try document.contents().elementsEqual(expected.utf8)
            #expect(transferred)
            flow.cancel(request)
            #expect(harness.pasteboard.string == nil)
            #expect(harness.engine.localChangeCount() == before)
            return actions
        }

        let notes = try verify(text, in: .secureNotes)
        let actions = try verify(text, in: .environments)
        #expect(!notes.isAvailable)
        let source = try #require(iOSEnvironmentSource(detail: actions.access, editing: true))
        defer { source.close() }
        let editor = iOSEnvironmentTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 400), textContainer: nil)
        editor.attach(to: source)
        await editor.highlighting?.value
        editor.layoutIfNeeded()
        #expect(editor.notices.text == "Line 6 repeats a variable name.")
        let manager = try #require(editor.textLayoutManager)
        let start = try #require(manager.textContentManager?.documentRange.location)
        var highlighted = false
        manager.enumerateRenderingAttributes(from: start, reverse: false) { _, attributes, _ in
            if attributes[.foregroundColor] as? UIColor == .systemBlue { highlighted = true }
            return true
        }
        #expect(highlighted)
        let range = (text as NSString).range(of: "茶")
        editor.textStorage.replaceCharacters(in: range, with: "changed")
        editor.textViewDidChange(editor)
        await editor.highlighting?.value
        let save = try #require(source.submit(onSaved: nil, dismiss: {}))
        await save.value
        #expect(!actions.isAvailable)
        try await store.sync()
        let edited = text.replacingOccurrences(of: "茶", with: "changed")
        _ = try verify(edited, in: .secureNotes)
        _ = try verify(edited, in: .environments)
        if origin == .picker || origin == .drop {
            let unchanged = try Data(contentsOf: file) == bytes
            #expect(unchanged)
        }
    }

    @Test(arguments: [true, false])
    func oneDroppedCopyOpensThePickerDraftWithoutChangingTheOriginal(compact: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedFolders = [
            FfiVaultFolder(id: "work", name: "Work", creationDate: nil, revisionDate: nil)
        ]
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.selectedFolderId = "work"
        let store = harness.store
        let input = iOSVaultInput(store: store, model: model, compact: compact, search: iOSVariableSearch())
        let file = harness.tempDir.appendingPathComponent(".env.local")
        let bytes = Data(document.utf8)
        try bytes.write(to: file)
        let chosen = try #require(input.beginImport())
        try #require(chosen.chooseFile(chosen.request))
        let reader = FileAccess().reader()
        let pick = try #require(chosen.receive(.success([file]), request: chosen.request, reader: reader))
        await pick.value
        let picked = try #require(chosen.source?.text)
        chosen.close()
        let candidate = fileProvider(file, type: compact ? .plainText : .data)
        let unsupported = fileProvider(file, type: .image)
        let rejected: [[NSItemProvider]] = [
            [], [unsupported], [candidate, candidate], [candidate, unsupported], [provider(bytes)],
            [fileProvider(file, type: .fileURL)], [fileProvider(file, type: .folder)],
        ]
        for group in rejected {
            #expect(!input.canDrop(group, owner: .vault))
            #expect(input.drop(group, owner: .vault) == nil)
        }
        for owner: iOSVaultInput.Owner in [.modal, .inactive, .textInput] {
            #expect(!input.canDrop([candidate], owner: owner))
            #expect(input.drop([candidate], owner: owner) == nil)
        }
        #expect(model.presentedEditorMode == nil)
        #expect(input.canDrop([candidate], owner: .vault))
        let flow = try #require(input.drop([candidate], owner: .vault))
        defer { flow.close() }
        let load = try #require(flow.operation)
        #expect(input.drop([candidate], owner: .vault) == nil)
        await load.value
        let draft = flow.mode.draft
        let same = flow.source?.text?.utf8.elementsEqual(picked.utf8) == true
        #expect(same)
        let exact = draft.notes.utf8.elementsEqual(bytes)
        #expect(exact)
        #expect(draft.name == ".env")
        #expect(draft.folderId == "work")
        #expect(flow.source?.isEditable == true)
        #expect(model.presentedEditorMode?.draft === draft)
        #expect(harness.engine.storedItems.isEmpty)
        let unchanged = try Data(contentsOf: file) == bytes
        #expect(unchanged)
    }

    @Test
    func dropReadsOnlyBoundedRegularUTF8Copies() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signIn(harness)
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let input = iOSVaultInput(store: harness.store, model: model, compact: false, search: iOSVariableSearch())
        let file = harness.tempDir.appendingPathComponent("generic.dat")
        let limit = EnvironmentImportPolicy.maximumUTF8Bytes
        let full = Data(("KEY=" + String(repeating: "X", count: limit - 4)).utf8)
        let samples: [(Data?, iOSEnvironmentImport.Failure?)] = [
            (nil, .file), (Data([0xFF]), .text), (Data("KEY=\0".utf8), .text),
            (full + Data([10]), .size), (full, nil),
        ]
        for (bytes, expected) in samples {
            if let bytes { try bytes.write(to: file) }
            let provider = fileProvider(bytes == nil ? nil : file)
            let flow = try #require(input.drop([provider], owner: .vault))
            defer { flow.close() }
            let task = try #require(flow.operation)
            await task.value
            #expect(flow.failure == expected)
            if expected == nil {
                let exact = flow.mode.draft.notes.utf8.elementsEqual(full)
                #expect(exact)
            } else {
                #expect(flow.source == nil)
                #expect(flow.mode.draft.notes.isEmpty)
            }
        }
        #expect(throws: iOSEnvironmentImport.Failure.file) {
            _ = try iOSEnvironmentFileReader.readCopy(harness.tempDir)
        }
        #expect(harness.engine.storedItems.isEmpty)
    }

    enum DropInterruption: CaseIterable, Sendable {
        case stop, dismiss, leaveWindow, newerImport, lock, signOut, replaceAccount, selection, width, sameID
    }

    @Test(arguments: DropInterruption.allCases)
    func delayedDropCannotCrossAWindowSelectionOrSession(_ interruption: DropInterruption) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let item = iOSTestFixtures.secureNote(id: "old", name: "Config", notes: "K=1\nK=2")
        harness.engine.storedItems = [item]
        try await signIn(harness)
        let store = harness.store
        let nextItemNumber = harness.engine.nextItemNumber
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.openVaultItemId = item.id
        model.openItemDetail(id: item.id)
        let input = iOSVaultInput(store: store, model: model, compact: false, search: iOSVariableSearch())
        let file = harness.tempDir.appendingPathComponent(".env")
        try Data(document.utf8).write(to: file)
        typealias Reply = @Sendable (URL?, Bool, (any Error)?) -> Void
        let (replies, pending) = AsyncStream<Reply>.makeStream()
        let delayed = NSItemProvider()
        delayed.suggestedName = ".env"
        delayed.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, visibility: .all) { reply in
            pending.yield(reply)
            pending.finish()
            return Progress(totalUnitCount: 1)
        }
        let flow = try #require(input.drop([delayed], owner: .vault))
        defer { flow.close() }
        let task = try #require(flow.operation)
        var iterator = replies.makeAsyncIterator()
        let response = await iterator.next()
        let reply = try #require(response)
        #expect(flow.isLoading)
        var replacement: iOSEnvironmentImport?
        defer { replacement?.close() }
        switch interruption {
        case .stop:
            flow.cancelLoad(flow.request)
            flow.close()
        case .dismiss:
            flow.presentation.wrappedValue = nil
        case .leaveWindow:
            flow.leaveVault()
        case .newerImport:
            flow.close()
            let other = try #require(input.paste(owner: .vault) { [provider(Data("NEW=untouched".utf8))] })
            replacement = other
            let newerLoad = try #require(other.operation)
            await newerLoad.value
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .signOut:
            try await store.signOut()
        case .replaceAccount:
            try await signIn(harness, email: "another@example.invalid")
        case .selection:
            model.openVaultItemId = nil
            model.openVaultItemId = item.id
        case .width:
            model.hideItemDetail(id: item.id, store: store)
        case .sameID:
            harness.engine.storedItems[0].notes = "K=3\nK=4"
            try store.reloadItemsFromSharedStorage()
        }
        reply(file, false, nil)
        await task.value
        #expect(flow.source == nil)
        #expect(flow.mode.draft.notes.isEmpty)
        #expect(!flow.isCurrent)
        #expect(model.presentedEditorMode?.draft === replacement?.mode.draft)
        if let replacement {
            let untouched = replacement.source?.text == "NEW=untouched"
            #expect(untouched)
        }
        #expect(harness.engine.nextItemNumber == nextItemNumber)
        #expect(harness.engine.storedItems.map(\.id) == (interruption == .signOut ? [] : [item.id]))
        #expect(harness.pasteboard.string == nil)
    }
}
