import AppKit
import Darwin
import RealCoffeeKit
import Testing
import UniformTypeIdentifiers
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct EnvironmentImportTests {
    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model = VaultSplitViewModel()
        let state = VaultMenuState()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        var focused = true
        var reads = 0
        var onRead: (@MainActor () -> Void)?
        var store: VaultStore { harness.store }
        var board: NSPasteboard { harness.pasteboard }
        func directory() throws -> URL {
            let resolved = realpath(harness.tempDir.path, nil)
            let path = try #require(resolved)
            defer { free(path) }
            return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        }

        var menu: VaultMenuContext {
            VaultMenuContext(store: store, model: model, state: state) { [weak self] in self?.focused == true }
        }
        lazy var responder = VaultImportResponder(menu: menu) { [unowned self] in
            reads += 1
            onRead?()
            return board
        }

        init(items: [FfiVaultItem] = []) async throws {
            harness.engine.storedFolders = [
                FfiVaultFolder(id: "work", name: "Work", creationDate: nil, revisionDate: nil),
                FfiVaultFolder(id: "home", name: "Home", creationDate: nil, revisionDate: nil),
            ]
            harness.engine.storedItems = items
            try await signIn()
            model.selectedSection = .folder(id: "work")
            state.marker.importer = responder
            window.contentView?.addSubview(state.marker)
        }

        func signIn() async throws {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: "import@example.invalid", masterPassword: UUID().uuidString
            )
        }

        func cleanup() {
            state.marker.removeFromSuperview()
            model.presentedEditorMode = nil
            harness.cleanup()
        }

        func put(_ text: String) throws {
            board.clearContents()
            try #require(board.setData(Data(text.utf8), forType: .string))
        }

        func session() throws -> ItemEditorSession {
            let mode = try #require(model.presentedEditorMode)
            return ItemEditorSession(store: store, model: model, mode: mode) { _ in true }
        }

        func cancel(_ editor: ItemEditorSession) throws {
            editor.cancel()
            let prompt = try #require(editor.confirmation)
            editor.discard(prompt)
            #expect(model.presentedEditorMode == nil)
            #expect(editor.draft.notes.isEmpty)
            #expect(store.items.isEmpty)
            #expect(harness.engine.createdNewItems.isEmpty)
        }
    }

    @MainActor
    private final class ScopedEditMenu: NSObject {
        let menu = NSMenu(title: "Edit")
        private let window: NSWindow

        init(window: NSWindow) {
            self.window = window
            super.init()
            let paste = menu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            paste.keyEquivalentModifierMask = .command
            paste.target = self
        }

        @objc func paste(_ sender: Any?) {
            _ = window.firstResponder?.tryToPerform(#selector(NSText.paste(_:)), with: sender)
        }

        func commandV() throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "v",
                charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9
            ))
            try #require(menu.performKeyEquivalent(with: event))
        }
    }

    private final class ScopedPasteTextView: NSTextView {
        var board: NSPasteboard?

        override func paste(_ sender: Any?) {
            guard let board else { return }
            _ = readSelection(from: board, type: .string)
        }
    }

    @Test
    func validationAndTextRespondersNeverReadTheBoard() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let responder = fixture.responder
        let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        try fixture.put("A=one")
        #expect(fixture.window.nextResponder === responder)
        #expect(responder.validateUserInterfaceItem(paste))
        fixture.focused = false
        #expect(!responder.validateUserInterfaceItem(paste))
        responder.paste(nil)
        fixture.focused = true
        let frame = NSRect(x: 0, y: 0, width: 180, height: 24)
        let controls: [NSView] = [
            NSSearchField(frame: frame), NSTextField(frame: frame), NSSecureTextField(frame: frame),
            NSTextView(frame: frame), EnvironmentSourceTextView(usingTextLayoutManager: false),
        ]
        for control in controls {
            fixture.window.contentView?.addSubview(control)
            try #require(fixture.window.makeFirstResponder(control))
            #expect(fixture.window.firstResponder?.responds(to: #selector(NSText.paste(_:))) == true)
            #expect(!responder.validateUserInterfaceItem(paste))
            responder.paste(nil)
            fixture.window.makeFirstResponder(nil)
            control.removeFromSuperview()
        }
        fixture.menu.newFolder()
        responder.paste(nil)
        fixture.model.isNewFolderSheetPresented = false
        fixture.menu.create(.login)
        let draft = try #require(fixture.model.presentedEditorMode?.draft)
        responder.paste(nil)
        #expect(fixture.model.presentedEditorMode?.draft === draft)
        #expect(draft.notes.isEmpty)
        #expect(fixture.reads == 0)
    }

    @Test
    func multipleItemsAndReentrantPasteCannotOpenADraft() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let items = [NSPasteboardItem(), NSPasteboardItem()]
        for item in items { try #require(item.setString("A=one", forType: .string)) }
        fixture.board.clearContents()
        try #require(fixture.board.writeObjects(items))
        fixture.responder.paste(nil)
        #expect(fixture.model.presentedEditorMode == nil)
        try fixture.put("MODE=first")
        fixture.onRead = { [weak fixture] in
            fixture?.menu.create(.card)
            fixture?.model.presentedEditorMode = nil
        }
        fixture.responder.paste(nil)
        #expect(fixture.reads == 2)
        #expect(fixture.model.presentedEditorMode == nil)
        #expect(fixture.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func editPasteAndCommandVFollowTheFocusedTextEditor() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let edit = ScopedEditMenu(window: fixture.window)
        let input = ScopedPasteTextView(frame: NSRect(x: 0, y: 0, width: 180, height: 80))
        input.board = fixture.board
        fixture.window.contentView?.addSubview(input)
        defer {
            fixture.window.makeFirstResponder(nil)
            input.removeFromSuperview()
        }
        try #require(fixture.window.makeFirstResponder(input))
        try #require(fixture.window.firstResponder === input)

        try fixture.put("A=one")
        edit.menu.performActionForItem(at: 0)
        let menuPastedIntoText = input.string == "A=one"
        #expect(menuPastedIntoText)
        input.setSelectedRange(NSRange(location: 0, length: input.string.utf16.count))
        try fixture.put("B=two")
        try edit.commandV()
        let shortcutPastedIntoText = input.string == "B=two"
        #expect(shortcutPastedIntoText)
        #expect(fixture.reads == 0)
        #expect(fixture.model.presentedEditorMode == nil)
        #expect(fixture.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func editPasteAndCommandVUseTheSameOrdinaryDraftAndSaveOnce() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let edit = ScopedEditMenu(window: fixture.window)
        try #require(fixture.window.makeFirstResponder(nil))
        try #require(fixture.window.firstResponder === fixture.window)
        #expect(fixture.model.selectedItemId == nil)
        try fixture.put("An unrelated paragraph.\n# A=comment")
        edit.menu.performActionForItem(at: 0)
        #expect(fixture.reads == 1)
        #expect(fixture.model.presentedEditorMode == nil)
        try fixture.put("MODE='unfinished")
        edit.menu.performActionForItem(at: 0)
        let invalid = try fixture.session()
        let input = EnvironmentSourceTextView(usingTextLayoutManager: false)
        let container = input.attach(to: invalid)
        await input.highlighting?.value
        #expect(!input.diagnostics.isHidden)
        #expect(input.isEditable)
        #expect(container.arrangedSubviews.contains(input.diagnostics))
        try fixture.cancel(invalid)
        #expect(input.string.isEmpty)

        let source = "\u{FEFF}# sample\r\nexport MODE='茶'\r\nEMPTY=\r\n"
        try fixture.put(source)
        try edit.commandV()
        #expect(fixture.reads == 3)
        let editor = try fixture.session()
        #expect(editor.draft.cipherType == .secureNote)
        #expect(editor.draft.name.isEmpty)
        #expect(editor.draft.folderId == "work")
        let exactDraft = editor.draft.notes.utf8.elementsEqual(source.utf8)
        #expect(exactDraft)
        #expect(fixture.harness.engine.createdNewItems.isEmpty)
        editor.draft.name = "Configuration"
        editor.draft.folderId = nil
        let save = try #require(editor.save())
        #expect(editor.save() == nil)
        await save.value
        #expect(fixture.harness.engine.createdNewItems.count == 1)
        #expect(fixture.store.items.count == 1)
        let item = try #require(fixture.model.selectedItem(in: fixture.store))
        #expect(item.cipherType == .secureNote)
        #expect(item.name == "Configuration")
        #expect(item.folderId == nil)
        let exactSaved = item.notes?.utf8.elementsEqual(source.utf8) == true
        #expect(exactSaved)
        let access = VaultDetailAccess(store: fixture.store, model: fixture.model, item: item)
        let content = ItemNotesContent.make(for: access, store: fixture.store, model: fixture.model)
        guard case .environment(let note) = content else {
            Issue.record("Expected environment rows")
            return
        }
        #expect(note.rows.count == 2)
        #expect(note.rows.allSatisfy { $0.value == nil })
    }

    @Test(arguments: [".env", ".env.local"])
    func oneHiddenFileOpensHighlightedAndCancelPreservesIt(name: String) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let url = try fixture.directory().appendingPathComponent(name, isDirectory: false)
        let bytes = Data("MODE=first\r\nNEXT='e\u{301}'  ".utf8)
        try bytes.write(to: url)
        let drop = VaultEnvironmentDrop(menu: fixture.menu)
        let provider = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
        #expect(!drop.accept([provider, provider]))
        #expect(!drop.accept([NSItemProvider(object: "A=one" as NSString)]))
        #expect(fixture.model.presentedEditorMode == nil)
        try #require(drop.accept([provider]))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while fixture.model.presentedEditorMode == nil && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let session = try fixture.session()
        #expect(session.draft.name.isEmpty)
        #expect(session.draft.folderId == "work")
        let exactDraft = session.draft.notes.utf8.elementsEqual(bytes)
        #expect(exactDraft)
        let input = EnvironmentSourceTextView(usingTextLayoutManager: false)
        let container = input.attach(to: session)
        await input.highlighting?.value
        #expect(input.font?.isFixedPitch == true)
        let exactInput = input.string.utf8.elementsEqual(bytes)
        #expect(exactInput)
        #expect(container.arrangedSubviews.contains(input.diagnostics))
        try fixture.cancel(session)
        let unchanged = try Data(contentsOf: url) == bytes
        #expect(unchanged)
    }

    @Test
    func rejectsNonlocalNonregularAndInexactInput() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let directory = try fixture.directory()
        let bytes = Data("KEY=value".utf8)
        let other = directory.appendingPathComponent("sample.env", isDirectory: false)
        try bytes.write(to: other)
        let link = directory.appendingPathComponent(".env", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        let folder = directory.appendingPathComponent(".env.folder", isDirectory: false)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let remote = try #require(URL(string: "file://remote.invalid/dir/.env"))
        let web = try #require(URL(string: "https://example.invalid/.env.local"))
        let missing = directory.appendingPathComponent(".env.missing", isDirectory: false)
        for url in [remote, web, missing, link, other, folder] {
            #expect(EnvironmentImport.read(url) == nil)
        }
        let file = directory.appendingPathComponent(".env.test", isDirectory: false)
        let utf16 = try #require("A=b".data(using: .utf16LittleEndian))
        for bad in [bytes + Data([0xFF]), bytes + Data([0]), utf16] {
            try bad.write(to: file)
            let request = try #require(fixture.responder.begin())
            await request.load(file)
            #expect(fixture.model.presentedEditorMode == nil)
        }
        let previousLimit = Data(("A=" + String(repeating: "茶", count: 9_998)).utf8)
        for bytes in [previousLimit, previousLimit + Data([10])] {
            let rejected = EnvironmentImport.source(bytes, from: .paste) == nil
            #expect(rejected)
        }
        try (previousLimit + previousLimit).write(to: file)
        #expect(EnvironmentImport.read(file) == nil)
    }

    @Test
    func importCountsBOMAndUnicodeBytesWithoutTruncating() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let file = try fixture.directory().appendingPathComponent(".env.local", isDirectory: false)
        let full = Data(("\u{FEFF}A=\t" + String(repeating: "茶", count: 2_477) + "\r\n").utf8)
        #expect(full.count == 7_439)
        let acceptedFull = EnvironmentImport.source(full, from: .paste)?.utf8.elementsEqual(full) == true
        let longer = full + Data([10])
        let declinedLonger = EnvironmentImport.source(longer, from: .paste) == nil
        let declinedFile = EnvironmentImport.source(longer, from: .file) == nil
        #expect(acceptedFull)
        #expect(declinedLonger)
        #expect(declinedFile)

        try full.write(to: file)
        let request = try #require(fixture.responder.begin())
        await request.load(file)
        let editor = try fixture.session()
        let exact = editor.draft.notes.utf8.elementsEqual(full)
        #expect(exact)
        try fixture.cancel(editor)

        try longer.write(to: file)
        #expect(EnvironmentImport.read(file) == nil)
        let oversized = try #require(fixture.responder.begin())
        await oversized.load(file)
        #expect(fixture.model.presentedEditorMode == nil)
        #expect(fixture.harness.engine.createdNewItems.isEmpty)
        let unchanged = try Data(contentsOf: file) == longer
        #expect(unchanged)
    }

    @Test
    func bothOriginsRejectBinaryControlsAndBrokenUTF8() {
        let prefix = Data("A=value".utf8)
        let whitespace: [UInt8] = [9, 10, 13]
        for origin in [EnvironmentImport.Origin.paste, .file] {
            #expect(EnvironmentImport.source(Data(), from: origin) == nil)
            for byte in UInt8(0)...31 where !whitespace.contains(byte) {
                let rejected = EnvironmentImport.source(prefix + Data([byte]), from: origin) == nil
                #expect(rejected)
            }
            for suffix in [Data([127]), Data([0xFF]), Data([0xE8, 0x8C])] {
                let rejected = EnvironmentImport.source(prefix + suffix, from: origin) == nil
                #expect(rejected)
            }
        }
    }

    @Test
    func malformedAssignmentsRemainIntactAndOnlyPasteRequiresACandidate() {
        let malformed = Data("\u{FEFF}MODE='e\u{301}\r\n未完成".utf8)
        for origin in [EnvironmentImport.Origin.paste, .file] {
            let exact = EnvironmentImport.source(malformed, from: origin)?.utf8.elementsEqual(malformed) == true
            #expect(exact)
        }
        let ordinary = Data("# no assignments\r\n".utf8)
        #expect(EnvironmentImport.source(ordinary, from: .paste) == nil)
        let exactFile = EnvironmentImport.source(ordinary, from: .file)?.utf8.elementsEqual(ordinary) == true
        #expect(exactFile)
    }

    @Test
    func detachingOnlyUnlinksTheImportResponder() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let window = fixture.window
        let importer = fixture.responder
        let original = importer.nextResponder
        let peer = NSResponder()
        peer.nextResponder = importer
        window.nextResponder = peer

        fixture.state.marker.removeFromSuperview()
        #expect(window.nextResponder === peer)
        #expect(peer.nextResponder === original)
        #expect(importer.nextResponder == nil)

        window.contentView?.addSubview(fixture.state.marker)
        #expect(window.nextResponder === importer)
        #expect(importer.nextResponder === peer)
        fixture.state.marker.removeFromSuperview()
        #expect(window.nextResponder === peer)
        #expect(peer.nextResponder === original)
        #expect(importer.nextResponder == nil)
        window.nextResponder = original
        peer.nextResponder = nil
    }

    @Test(arguments: [false, true], [false, true])
    func copyAndImportRestoreTheResponderChain(copyFirst: Bool, removeCopyFirst: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let window = fixture.window
        let content = try #require(window.contentView)
        let marker = fixture.state.marker
        marker.removeFromSuperview()
        let original = window.nextResponder
        let successor = NSResponder()
        successor.nextResponder = original
        window.nextResponder = successor
        defer {
            window.nextResponder = original
            successor.nextResponder = nil
        }

        try #require(window.makeFirstResponder(nil))
        try #require(window.firstResponder === window)
        try fixture.put("An unrelated paragraph.")
        let copy = VaultCopyResponder()
        copy.context = fixture.menu
        let importer = fixture.responder
        if copyFirst { copy.attach(to: window) }
        content.addSubview(marker)
        if !copyFirst { copy.attach(to: window) }
        if copyFirst {
            #expect(window.nextResponder === importer)
            #expect(importer.nextResponder === copy)
            #expect(copy.nextResponder === successor)
        } else {
            #expect(window.nextResponder === copy)
            #expect(copy.nextResponder === importer)
            #expect(importer.nextResponder === successor)
        }

        let edit = ScopedEditMenu(window: window)
        withExtendedLifetime(edit) { edit.menu.performActionForItem(at: 0) }
        #expect(fixture.reads == 1)
        #expect(fixture.model.presentedEditorMode == nil)

        if removeCopyFirst {
            copy.attach(to: nil)
            #expect(window.nextResponder === importer)
            #expect(importer.nextResponder === successor)
            marker.removeFromSuperview()
        } else {
            marker.removeFromSuperview()
            #expect(window.nextResponder === copy)
            #expect(copy.nextResponder === successor)
            copy.attach(to: nil)
        }
        #expect(window.nextResponder === successor)
        #expect(successor.nextResponder === original)
        #expect(importer.nextResponder == nil)
        #expect(copy.nextResponder == nil)
    }

    @Test
    func replacingCopyBehindImportReleasesDetachedResponders() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let window = fixture.window
        let marker = fixture.state.marker
        marker.removeFromSuperview()
        let original = window.nextResponder
        let replacement = VaultCopyResponder()
        replacement.context = fixture.menu
        weak var oldCopy: VaultCopyResponder?
        weak var oldImporter: VaultImportResponder?
        let request = try autoreleasepool {
            let previous = VaultCopyResponder()
            oldCopy = previous
            previous.context = fixture.menu
            previous.attach(to: window)
            window.contentView?.addSubview(marker)
            let stale = try #require(fixture.responder.begin())
            let importer = VaultImportResponder(menu: fixture.menu) {
                fixture.reads += 1
                return fixture.board
            }
            oldImporter = importer
            marker.importer = importer
            #expect(fixture.responder.nextResponder == nil)
            stale.finish(Data("LATE=one".utf8), from: .paste)
            #expect(fixture.model.presentedEditorMode == nil)
            let pending = try #require(importer.begin())

            replacement.attach(to: window)
            #expect(window.nextResponder === replacement)
            #expect(replacement.nextResponder === importer)
            #expect(importer.nextResponder === original)
            #expect(previous.nextResponder == nil)
            marker.removeFromSuperview()
            #expect(importer.nextResponder == nil)
            return pending
        }
        #expect(oldCopy == nil)
        #expect(marker.importer == nil)
        #expect(oldImporter == nil)
        #expect(replacement.nextResponder === original)
        replacement.attach(to: nil)
        #expect(window.nextResponder === original)
        request.finish(Data("LATE=one".utf8), from: .paste)
        #expect(fixture.model.presentedEditorMode == nil)
        #expect(fixture.reads == 0)
    }

    @Test
    func delayedImportDoesNotInheritRepromptApproval() async throws {
        var item = TestFixtures.secureNote(id: "one", name: "One", notes: nil, folderId: "work")
        item.reprompt = 1
        let fixture = try await Fixture(items: [item])
        defer { fixture.cleanup() }
        let model = fixture.model
        model.selectedItemId = item.id
        let request = try #require(fixture.responder.begin())
        model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        let verified = await model.submitRepromptPassword(for: item, store: fixture.store)
        try #require(verified)
        request.finish(Data("LATE=one".utf8), from: .paste)
        #expect(model.presentedEditorMode == nil)
        #expect(fixture.harness.engine.createdNewItems.isEmpty)
    }

    @Test(arguments: ["row", "section", "folder", "folderFilter"])
    func delayedRepliesCannotPublishAfterSelectionRoundTrips(selection: String) async throws {
        let items = [
            TestFixtures.secureNote(id: "one", name: "One", notes: nil, folderId: "work"),
            TestFixtures.secureNote(id: "two", name: "Two", notes: nil, folderId: "work"),
        ]
        let fixture = try await Fixture(items: items)
        defer { fixture.cleanup() }
        let model = fixture.model
        model.selectedItemId = "one"
        if selection == "section" { model.selectedSection = .allItems }
        if selection == "folderFilter" {
            model.selectedSection = .allItems
            model.selectedFolderId = "work"
        }
        let url = try fixture.directory().appendingPathComponent(".env.local", isDirectory: false)
        let bytes = Data("LATE=one".utf8)
        try bytes.write(to: url)
        let request = try #require(fixture.responder.begin())
        switch selection {
        case "row":
            model.selectedItemId = "two"
            model.selectedItemId = "one"
        case "section":
            model.selectedSection = .secureNotes
            model.selectedSection = .allItems
        case "folder":
            model.selectedSection = .folder(id: "home")
            model.selectedSection = .folder(id: "work")
        default:
            model.selectedFolderId = "home"
            model.selectedFolderId = "work"
        }
        await request.load(url)
        #expect(model.presentedEditorMode == nil)
        request.finish(bytes, from: .paste)
        #expect(model.presentedEditorMode == nil)
        let vaultUnchanged = fixture.harness.engine.storedItems == items
        #expect(vaultUnchanged)
        #expect(fixture.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func delayedInputSurvivesAnUnrelatedSyncAndRepeatedSelection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let request = try #require(fixture.responder.begin())

        fixture.harness.engine.storedFolders.removeAll { $0.id == "home" }
        _ = try await fixture.store.sync()
        #expect(fixture.store.folders.map(\.id) == ["work"])
        model.refreshUsageSnapshot(in: fixture.store)
        model.selectedSection = .folder(id: "work")
        model.selectedFolderId = nil
        model.selectedItemId = nil
        fixture.responder.update(fixture.menu)

        request.finish(Data("MODE=one".utf8), from: .paste)
        let editor = try fixture.session()
        #expect(editor.draft.folderId == "work")
        try fixture.cancel(editor)
    }

    @Test(arguments: ["lock", "signOut", "replace", "close", "draft", "discard", "supersede", "focus"])
    func delayedRepliesCannotPublishAcrossBoundaries(boundary: String) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let responder = fixture.responder
        let url = try fixture.directory().appendingPathComponent(".env.local", isDirectory: false)
        try Data("LATE=two".utf8).write(to: url)
        let request = try #require(responder.begin())
        var expected: ItemEditorViewModel?
        switch boundary {
        case "lock":
            try await fixture.store.lock()
            try await fixture.store.unlockWithPassword(fixture.harness.engine.expectedMasterPassword)
        case "signOut":
            try await fixture.store.signOut()
        case "replace":
            try await fixture.signIn()
            responder.update(fixture.menu)
        case "close":
            fixture.state.marker.removeFromSuperview()
            fixture.window.contentView?.addSubview(fixture.state.marker)
        case "draft", "discard":
            fixture.menu.create(.secureNote)
            expected = try #require(fixture.model.presentedEditorMode?.draft)
            if boundary == "discard" {
                fixture.model.presentedEditorMode = nil
                expected = nil
            }
        case "supersede":
            try fixture.put("Unrelated")
            responder.paste(nil)
        default:
            fixture.focused = false
        }
        await request.load(url)
        request.finish(Data("LATE=one".utf8), from: .paste)
        #expect(fixture.model.presentedEditorMode?.draft === expected)
        #expect(expected?.notes.isEmpty != false)
        #expect(fixture.harness.engine.createdNewItems.isEmpty)
    }
}
