import AppKit
import Darwin
import RealCoffeeKit
import Testing
import UniformTypeIdentifiers
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct EnvironmentExportTests {
    private typealias Fixture = EnvironmentImportTests.Fixture
    private let source = "\u{FEFF}# header\r\n\r\nexport KEY = \"茶\r\n${HOST}\" # tail\r\nEMPTY=\r\nKEY='e\u{301}#='"
    private let files = FileManager.default

    private func directory(_ fixture: Fixture, named name: String = "output") throws -> URL {
        let url = try fixture.directory().appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func note(_ text: String) -> FfiVaultItem {
        TestFixtures.secureNote(
            id: "fixture", name: "Not part of the source", notes: text,
            fields: [FfiVaultField(name: "Extra", fieldType: .hidden, value: "Other", linkedId: nil)],
            folderId: "work"
        )
    }

    private func open(_ fixture: Fixture, retaining previous: EnvironmentNote? = nil) -> EnvironmentNote? {
        guard let item = fixture.model.selectedItem(in: fixture.store) else { return nil }
        let access = VaultDetailAccess(store: fixture.store, model: fixture.model, item: item)
        let content = ItemNotesContent.make(
            for: access, store: fixture.store, model: fixture.model, retaining: previous
        )
        guard case .environment(let note) = content else { return nil }
        return note
    }

    private func reopen(_ fixture: Fixture) throws -> EnvironmentNote {
        let selected = try #require(fixture.model.selectedItemId)
        fixture.model.selectedItemId = nil
        try fixture.store.reloadItemsFromSharedStorage()
        fixture.model.selectedItemId = selected
        let opened = try #require(open(fixture))
        try #require(opened.canExport && !opened.rows.isEmpty)
        #expect(opened.rows.allSatisfy { $0.value == nil })
        return opened
    }

    private func choose(_ note: EnvironmentNote, _ url: URL) throws -> EnvironmentExport {
        let request = try #require(note.beginExport())
        request.select(url.lastPathComponent, in: url.deletingLastPathComponent(), confirmed: true)
        return request
    }

    private func run(_ tool: String, _ arguments: [String]) throws -> Data {
        let command = Process()
        let output = Pipe()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/\(tool)")
        command.arguments = arguments
        command.environment = [:]
        command.standardOutput = output
        command.standardError = FileHandle.nullDevice
        try command.run()
        command.waitUntilExit()
        try #require(command.terminationStatus == 0)
        return output.fileHandleForReading.readDataToEndOfFile()
    }

    private func compare(_ output: URL, with input: URL) throws {
        _ = try run("cmp", ["-s", input.path, output.path])
        let mode = try run("stat", ["-f", "%Lp", output.path])
        #expect(mode == Data("600\n".utf8))
        let names = try files.contentsOfDirectory(atPath: output.deletingLastPathComponent().path)
        #expect(names == [output.lastPathComponent])
    }

    private func save(_ session: ItemEditorSession) async throws {
        let task = try #require(session.save())
        await task.value
    }

    private func edit(_ fixture: Fixture, replacing range: NSRange, with text: String) async throws {
        let item = try #require(fixture.model.selectedItem(in: fixture.store))
        try #require(fixture.model.beginEditing(item, store: fixture.store))
        let session = try fixture.session()
        let input = EnvironmentSourceTextView(usingTextLayoutManager: false)
        let container = input.attach(to: session)
        input.setSelectedRange(range)
        input.insertText(text, replacementRange: range)
        await input.highlighting?.value
        #expect(container.arrangedSubviews.contains(input.diagnostics))
        try await save(session)
    }

    enum Origin: CaseIterable, Sendable { case paste, drop, existing }

    @Test(arguments: Origin.allCases, [false, true])
    func savedSourceAndOneEditRoundTripThroughPrivateFiles(origin: Origin, finalNewline: Bool) async throws {
        try await roundTrip(origin: origin, finalNewline: finalNewline, copyOccurrence: false)
    }

    @Test(arguments: Origin.allCases, [false, true])
    func revealAndCopyOneDuplicateBeforeEditingAndExporting(origin: Origin, finalNewline: Bool) async throws {
        try await roundTrip(origin: origin, finalNewline: finalNewline, copyOccurrence: true)
    }

    private func revealAndCopyLastValue(_ note: EnvironmentNote, source: String, board: NSPasteboard) throws {
        let count = board.changeCount
        try #require(note.toggleSource())
        let exactSource = note.sourceText?.utf8.elementsEqual(source.utf8) == true
        #expect(exactSource)
        #expect(note.rows.isEmpty)
        try #require(note.toggleSource())
        #expect(note.rows.allSatisfy { $0.value == nil })
        try #require(note.rows.map(\.id) == [3, 5, 6])
        let line = try #require(note.rows.last?.id)
        try #require(note.toggle(line))
        let literal = "e\u{301}#="
        let onlyLastRevealed = note.rows.map(\.value) == [nil, nil, literal]
        #expect(onlyLastRevealed)
        #expect(board.changeCount == count)

        try #require(note.copy(.value(line)))
        #expect(board.changeCount != count)
        #expect(board.pasteboardItems?.count == 1)
        #expect(board.types?.contains(.concealed) == true)
        let exactCopy = board.string(forType: .string)?.utf8.elementsEqual(literal.utf8) == true
        #expect(exactCopy)
        let neighborsMasked = note.rows.map(\.value) == [nil, nil, literal]
        #expect(neighborsMasked)
    }

    private func roundTrip(origin: Origin, finalNewline: Bool, copyOccurrence: Bool) async throws {
        let source = self.source + (finalNewline ? "\r\n" : "")
        let fixture = try await Fixture(items: origin == .existing ? [note(source)] : [])
        defer { fixture.cleanup() }
        let input = try directory(fixture, named: "input").appendingPathComponent(".env.local", isDirectory: false)
        let output = try directory(fixture).appendingPathComponent(".env.production", isDirectory: false)
        try Data(source.utf8).write(to: input)
        try fixture.put(origin == .paste ? source : "Other clipboard content")
        var count = fixture.board.changeCount
        switch origin {
        case .paste:
            try #require(fixture.window.makeFirstResponder(nil))
            let edit = EnvironmentImportTests.ScopedEditMenu(window: fixture.window)
            try edit.commandV()
        case .drop:
            let provider = NSItemProvider(item: input as NSURL, typeIdentifier: UTType.fileURL.identifier)
            let drop = VaultEnvironmentDrop(menu: fixture.menu)
            try #require(drop.accept([provider]))
            let deadline = ContinuousClock.now + .seconds(5)
            while fixture.model.presentedEditorMode == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        case .existing:
            fixture.model.selectedItemId = "fixture"
        }
        if origin != .existing {
            let session = try fixture.session()
            session.draft.name = "Configuration"
            try await save(session)
            #expect(fixture.harness.engine.createdNewItems.count == 1)
        }
        let opened = try reopen(fixture)
        #expect(opened.rows.map(\.isDuplicate) == [true, false, true])
        let request = try choose(opened, output)
        let saved = try await request.finish(.OK, url: output)
        try #require(saved)
        try compare(output, with: input)
        #expect(fixture.board.changeCount == count)
        if copyOccurrence {
            try revealAndCopyLastValue(opened, source: source, board: fixture.board)
            count = fixture.board.changeCount
        }

        let range = (source as NSString).range(of: "茶")
        try await edit(fixture, replacing: range, with: "changed")
        #expect(!opened.canExport)
        #expect(opened.rows.isEmpty)
        let expected = input.deletingLastPathComponent().appendingPathComponent("edited", isDirectory: false)
        try Data(source.replacingOccurrences(of: "茶", with: "changed").utf8).write(to: expected)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: output.path)
        let edited = try reopen(fixture)
        #expect(edited.rows.map(\.isDuplicate) == [true, false, true])
        let replacement = try choose(edited, output)
        let replaced = try await replacement.finish(.OK, url: output)
        try #require(replaced)
        try compare(output, with: expected)
        let originalIntact = try Data(contentsOf: input).elementsEqual(source.utf8)
        #expect(originalIntact)
        #expect(fixture.board.changeCount == count)
        #expect(fixture.reads == (origin == .paste ? 1 : 0))
    }

    @Test
    func bothCategoriesExportTheSameSavedBytesWithoutWritingTheVault() async throws {
        let item = note(source)
        let fixture = try await Fixture(items: [item])
        defer { fixture.cleanup() }
        let folder = try directory(fixture)
        let version = try #require(fixture.store.itemVersion(for: item.id))
        let changes = fixture.harness.engine.localChangeCount()
        let copies = fixture.board.changeCount
        for section in [VaultSidebarSection.secureNotes, .environments] {
            fixture.menu.go(to: section)
            #expect(fixture.model.selectedSection == section)
            let ids = fixture.model.filteredItems(in: fixture.store).map(\.id)
            try #require(ids == [item.id])
            fixture.model.selectedItemId = ids.first
            let detail = try #require(open(fixture))
            #expect(detail.rows.allSatisfy { $0.value == nil })
            let name = section == .environments ? ".env" : ".env.notes"
            let output = folder.appendingPathComponent(name, isDirectory: false)
            let request = try choose(detail, output)
            let saved = try await request.finish(.OK, url: output)
            try #require(saved)
            let exact = try Data(contentsOf: output).elementsEqual(source.utf8)
            #expect(exact)
            #expect(fixture.store.itemVersion(for: item.id) == version)
        }
        #expect(fixture.board.changeCount == copies)
        #expect(fixture.harness.engine.localChangeCount() == changes)
    }

    @Test
    func onlyCompleteActiveSecureNotesOfferExportAfterCorrection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        var deleted = note(source)
        deleted.deletedDate = "2026-12-20T00:00:00Z"
        var items = ["", "# comment", "KEY=one\nSome prose", "KEY='open"].map { note($0) }
        items.append(TestFixtures.login(id: "login", name: "Other", notes: source))
        items.append(deleted)
        for item in items {
            fixture.harness.engine.storedItems = [item]
            try fixture.store.reloadItemsFromSharedStorage()
            fixture.model.selectedItemId = item.id
            #expect(open(fixture)?.canExport != true)
            #expect(open(fixture)?.beginExport() == nil)
        }
        let malformed = "KEY='open"
        fixture.harness.engine.storedItems = [note(malformed)]
        try fixture.store.reloadItemsFromSharedStorage()
        try await edit(fixture, replacing: NSRange(location: malformed.utf16.count, length: 0), with: "'")
        let output = try directory(fixture).appendingPathComponent(".env", isDirectory: false)
        let opened = try reopen(fixture)
        let request = try choose(opened, output)
        let saved = try await request.finish(.OK, url: output)
        #expect(saved)
        let exact = try Data(contentsOf: output).elementsEqual((malformed + "'").utf8)
        #expect(exact)
    }

    @Test
    func existingProtectedNoteBeyondImportSizeRequiresCurrentApproval() async throws {
        let body = "KEY=" + String(repeating: "x", count: 8_000)
        var item = note(body)
        item.reprompt = 1
        let fixture = try await Fixture(items: [item])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = item.id
        #expect(open(fixture) == nil)
        fixture.model.repromptPassword = UUID().uuidString
        let rejected = await fixture.model.submitRepromptPassword(for: item, store: fixture.store)
        #expect(!rejected)
        #expect(open(fixture) == nil)
        try await verify(fixture)
        let opened = try #require(open(fixture))
        let output = try directory(fixture).appendingPathComponent(".env", isDirectory: false)
        let request = try choose(opened, output)
        let saved = try await request.finish(.OK, url: output)
        #expect(saved)
        let exact = try Data(contentsOf: output).elementsEqual(body.utf8)
        #expect(exact)
        try await fixture.store.lock()
        #expect(!opened.canExport)
        #expect(opened.beginExport() == nil)
    }

    private func verify(_ fixture: Fixture) async throws {
        let item = try #require(fixture.model.selectedItem(in: fixture.store))
        fixture.model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        let verified = await fixture.model.submitRepromptPassword(for: item, store: fixture.store)
        try #require(verified)
    }

    private func refreshedDetail(_ fixture: Fixture, replacing previous: EnvironmentNote) throws -> EnvironmentNote {
        let state = previous.exportState
        let fresh = try #require(open(fixture, retaining: previous))
        previous.invalidate()
        #expect(fresh !== previous)
        #expect(fresh.exportState === state)
        #expect(fresh.rows.count == 3)
        let masked = fresh.sourceText == nil && fresh.rows.allSatisfy { $0.value == nil }
        #expect(masked)
        let retired = previous.rows.isEmpty && previous.sourceText == nil
        #expect(retired)
        #expect(!previous.toggle(3))
        #expect(!previous.toggleSource())
        #expect(!previous.copy(.all))
        #expect(previous.beginExport() == nil)
        return fresh
    }

    enum PanelOutcome: CaseIterable, Sendable {
        case confirm, cancel, quickAccess, unrelatedWindow, newerRequest, dismiss, reprompt
    }

    @Test(arguments: PanelOutcome.allCases)
    func savePanelFocusRetiresDisclosuresAndOnlyItsLiveReplyCanExport(outcome: PanelOutcome) async throws {
        var item = note(source)
        item.reprompt = 1
        let fixture = try await Fixture(items: [item])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = item.id
        try await verify(fixture)
        let before = fixture.board.changeCount
        let opened = try #require(open(fixture))
        if outcome == .confirm {
            try #require(opened.toggleSource())
        } else {
            try #require(opened.toggle(3))
        }
        fixture.model.presentation.menuState = fixture.state
        let hide = try #require(fixture.menu.toggleDetails)
        let request = try #require(opened.beginExport())
        let panel = try #require(request.makePanel())
        fixture.menu.mainWindowResigned()
        hide()
        #expect(fixture.model.presentation.showsDetails)
        let remasked = try refreshedDetail(fixture, replacing: opened)
        #expect(!remasked.toggleSource())
        let focus = fixture.state.focusRevision
        fixture.menu.otherWindowFocused(panel)
        #expect(fixture.state.focusRevision != focus)
        let detail = try refreshedDetail(fixture, replacing: remasked)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 1)
        let folder = try directory(fixture)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let prior = Data("previous".utf8)
        try prior.write(to: output)
        request.select(".env", in: folder, confirmed: true)
        switch outcome {
        case .confirm:
            break
        case .cancel:
            let cancelled = try await request.finish(.cancel, url: nil)
            #expect(!cancelled)
        case .quickAccess:
            switchToQuickAccess(fixture)
            #expect(!detail.toggleSource())
            #expect(!detail.copy(.all))
            #expect(detail.beginExport() == nil)
        case .unrelatedWindow:
            let other = NSPanel(
                contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true
            )
            fixture.menu.otherWindowFocused(other)
        case .newerRequest:
            let newer = try #require(detail.beginExport())
            newer.cancel()
        case .dismiss:
            detail.invalidate()
        case .reprompt:
            fixture.model.endDetailReveal()
            try await verify(fixture)
        }
        let exported = try await request.finish(.OK, url: output)
        #expect(exported == (outcome == .confirm))
        let expected = outcome == .confirm ? Data(source.utf8) : prior
        let exact = try Data(contentsOf: output) == expected
        #expect(exact)
        #expect(try files.contentsOfDirectory(atPath: folder.path) == [".env"])
        #expect(fixture.board.changeCount == before)
    }

    private func switchToQuickAccess(_ fixture: Fixture) {
        let quick = QuickAccessPanelController(
            store: fixture.store, viewModel: QuickAccessViewModel(), mainModel: fixture.model
        )
        quick.beginPresentation()
        quick.dismiss(restoreFocus: false)
    }

    enum Change: CaseIterable, Sendable {
        case lock, signOut, session, store, selection, section, reprompt, revision, replacement
        case folder, favorite, trash, deletion, dismissal, superseded, editor, quickAccess
    }

    private func interrupt(_ change: Change, fixture: Fixture, opened: EnvironmentNote) async throws {
        let model = fixture.model
        let store = fixture.store
        let original = try #require(model.selectedItem(in: store))
        switch change {
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(fixture.harness.engine.expectedMasterPassword)
        case .signOut:
            try await store.signOut()
            fixture.harness.engine.storedItems = [original]
            try await fixture.signIn()
        case .session:
            try await fixture.signIn()
        case .store:
            let other = try await Fixture(items: [original])
            defer { other.cleanup() }
            _ = model.selectedItem(in: other.store)
            _ = model.selectedItem(in: store)
        case .selection:
            model.selectedItemId = nil
            model.selectedItemId = original.id
        case .section:
            model.selectedSection = .allItems
            model.selectedSection = .folder(id: "work")
        case .reprompt:
            model.endDetailReveal()
        case .quickAccess:
            switchToQuickAccess(fixture)
        case .editor:
            model.presentedEditorMode = .create(.secureNote)
            model.presentedEditorMode = nil
        case .dismissal:
            opened.invalidate()
        case .superseded:
            let next = try #require(opened.beginExport())
            next.cancel()
        case .revision, .replacement, .folder, .favorite, .trash, .deletion:
            var changed = original
            if change == .revision || change == .folder || change == .favorite {
                changed.revisionDate = "2026-12-27T12:00:01Z"
            }
            if change == .replacement { changed.notes = "KEY=e\u{301}" }
            if change == .folder { changed.folderId = "home" }
            if change == .favorite { changed.favorite.toggle() }
            if change == .trash { changed.deletedDate = "2026-12-27T12:00:01Z" }
            fixture.harness.engine.storedItems = change == .deletion ? [] : [changed]
            _ = try await store.sync()
            if change == .folder || change == .favorite {
                #expect(open(fixture)?.canExport == true)
            }
            fixture.harness.engine.storedItems = [original]
            _ = try await store.sync()
        }
        if open(fixture) == nil { try await verify(fixture) }
        try #require(open(fixture)?.canExport == true)
        if change == .folder || change == .favorite {
            #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 1)
        }
    }

    @Test(arguments: Change.allCases, [false, true])
    func stalePanelAndStagedCallbacksCannotRevive(change: Change, staged: Bool) async throws {
        var item = note("KEY=é")
        item.reprompt = 1
        let fixture = try await Fixture(items: [item])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = item.id
        try await verify(fixture)
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let previous = Data("previous".utf8)
        try previous.write(to: output)
        let request = try choose(opened, output)
        if !staged { try await interrupt(change, fixture: fixture, opened: opened) }
        var reached = false
        let exported = try await request.finish(.OK, url: output, afterStaging: {
            reached = true
            let names = try files.contentsOfDirectory(atPath: folder.path)
            try #require(names.count == 2)
            try await interrupt(change, fixture: fixture, opened: opened)
        })
        #expect(reached == staged)
        #expect(!exported)
        let intact = try Data(contentsOf: output) == previous
        #expect(intact)
        #expect(try files.contentsOfDirectory(atPath: folder.path) == [".env"])
    }

    @Test
    func unrelatedSyncKeepsTheSameProtectedExportCurrent() async throws {
        var item = note(source)
        item.reprompt = 1
        let fixture = try await Fixture(items: [item])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = item.id
        try await verify(fixture)
        let opened = try #require(open(fixture))
        let output = try directory(fixture).appendingPathComponent(".env", isDirectory: false)
        let request = try choose(opened, output)
        _ = try await fixture.store.sync()
        let saved = try await request.finish(.OK, url: output, afterStaging: {
            let other = TestFixtures.secureNote(id: "other", name: "Other", notes: "SECOND=value")
            fixture.harness.engine.storedItems = [other, item]
            _ = try await fixture.store.sync()
        })
        #expect(saved)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 1)
        let exact = try Data(contentsOf: output).elementsEqual(source.utf8)
        #expect(exact)
    }

    @Test
    func cancelAbortAndUnconfirmedEditsInvalidateEarlierFilenameCallbacks() async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let first = folder.appendingPathComponent(".env", isDirectory: false)
        let second = folder.appendingPathComponent(".env.production", isDirectory: false)
        let previous = Data("previous".utf8)
        try previous.write(to: first)
        let request = try choose(opened, first)
        let cancelled = try await request.finish(.cancel, url: first)
        #expect(!cancelled)
        let stale = try await request.finish(.OK, url: first)
        #expect(!stale)
        let editing = try choose(opened, first)
        editing.select(second.lastPathComponent, in: folder, confirmed: false)
        await #expect(throws: EnvironmentExport.Failure.destination) {
            try await editing.finish(.OK, url: first)
        }
        let aborted = try #require(opened.beginExport())
        await #expect(throws: EnvironmentExport.Failure.panel) {
            try await aborted.finish(.abort, url: nil)
        }
        let changed = try choose(opened, first)
        await #expect(throws: EnvironmentExport.Failure.destination) {
            try await changed.finish(.OK, url: second)
        }
        let new = try choose(opened, second)
        let noDestination = try await new.finish(.cancel, url: nil)
        #expect(!noDestination)
        let intact = try Data(contentsOf: first) == previous
        #expect(intact)
        #expect(try files.contentsOfDirectory(atPath: folder.path) == [".env"])
    }

    @Test
    func symbolicLinksAreNeverExportDestinationsOrParentDirectories() async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let real = folder.appendingPathComponent("original", isDirectory: false)
        let link = folder.appendingPathComponent(".env", isDirectory: false)
        let parent = try fixture.directory().appendingPathComponent("link", isDirectory: true)
        let previous = Data("previous".utf8)
        try previous.write(to: real)
        try files.createSymbolicLink(at: link, withDestinationURL: real)
        try files.createSymbolicLink(at: parent, withDestinationURL: folder)
        for output in [link, parent.appendingPathComponent("original", isDirectory: false)] {
            let request = try choose(opened, output)
            await #expect(throws: EnvironmentExport.Failure.destination) {
                try await request.finish(.OK, url: output)
            }
        }
        #expect(try files.destinationOfSymbolicLink(atPath: link.path) == real.path)
        let intact = try Data(contentsOf: real) == previous
        #expect(intact)
        #expect(try files.contentsOfDirectory(atPath: folder.path).sorted() == [".env", "original"])
    }

    @Test(arguments: [false, true])
    func partialWriteFailureAndCancellationDiscardOnlyPrivateStaging(replacing: Bool) async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let previous = Data("previous".utf8)
        if replacing { try previous.write(to: output) }
        let failed = try choose(opened, output)
        var operations = EnvironmentExport.FileOperations()
        operations.write = { descriptor, bytes in
            var info = stat()
            let status = fstat(descriptor, &info)
            try #require(status == 0)
            #expect(info.st_mode & 0o7777 == 0o600)
            let count = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int in
                guard let address = buffer.baseAddress else { return 0 }
                return Darwin.write(descriptor, address, 1)
            }
            try #require(count == 1)
            throw EnvironmentExport.Failure.write
        }
        await #expect(throws: EnvironmentExport.Failure.write) {
            try await failed.finish(.OK, url: output, operations: operations)
        }
        let expected = replacing ? [".env"] : []
        #expect(try files.contentsOfDirectory(atPath: folder.path) == expected)
        let cancelled = try choose(opened, output)
        var staged = false
        let result = try await cancelled.finish(.OK, url: output, afterStaging: {
            let names = try files.contentsOfDirectory(atPath: folder.path)
            let name = try #require(names.first { $0 != output.lastPathComponent })
            let temporary = folder.appendingPathComponent(name, isDirectory: false)
            let mode = try run("stat", ["-f", "%Lp", temporary.path])
            #expect(mode == Data("600\n".utf8))
            staged = true
            cancelled.cancel()
        })
        #expect(staged && !result)
        if replacing {
            let intact = try Data(contentsOf: output) == previous
            #expect(intact)
        }
        #expect(try files.contentsOfDirectory(atPath: folder.path) == expected)
    }

    enum DestinationChange: CaseIterable, Sendable { case appeared, replaced, modified, removed, linked, directory }

    @Test(arguments: DestinationChange.allCases, [false, true])
    func destinationChangesNeverGainReplacementConsent(change: DestinationChange, staged: Bool) async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let moved = try fixture.directory().appendingPathComponent("moved", isDirectory: true)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let previous = Data("previous".utf8)
        let foreign = Data("new content".utf8)
        if change != .appeared { try previous.write(to: output) }
        let request = try choose(opened, output)

        func alter() throws {
            switch change {
            case .appeared, .modified:
                try foreign.write(to: output)
            case .replaced:
                try foreign.write(to: output, options: .atomic)
            case .removed:
                try files.removeItem(at: output)
            case .linked:
                let target = folder.appendingPathComponent("other", isDirectory: false)
                try files.moveItem(at: output, to: target)
                try files.createSymbolicLink(at: output, withDestinationURL: target)
            case .directory:
                try files.moveItem(at: folder, to: moved)
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                try foreign.write(to: output)
            }
        }

        if !staged { try alter() }
        var reached = false
        await #expect(throws: EnvironmentExport.Failure.destination) {
            try await request.finish(.OK, url: output, afterStaging: {
                reached = true
                if staged { try alter() }
            })
        }
        #expect(reached == staged)
        var names = [".env"]
        if change == .removed {
            names = []
        } else if change == .linked {
            names.append("other")
            let target = folder.appendingPathComponent("other", isDirectory: false)
            #expect(try files.destinationOfSymbolicLink(atPath: output.path) == target.path)
            let intact = try Data(contentsOf: target) == previous
            #expect(intact)
        } else {
            let intact = try Data(contentsOf: output) == foreign
            #expect(intact)
            if change == .directory {
                #expect(try files.contentsOfDirectory(atPath: moved.path) == [".env"])
                let original = moved.appendingPathComponent(".env", isDirectory: false)
                let oldIntact = try Data(contentsOf: original) == previous
                #expect(oldIntact)
            }
        }
        #expect(try files.contentsOfDirectory(atPath: folder.path).sorted() == names)
    }

    @Test(arguments: [false, true])
    func substitutedStagingNameIsNeitherPublishedNorDeleted(truncationFails: Bool) async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let moved = folder.appendingPathComponent("moved", isDirectory: false)
        let foreign = Data("other file".utf8)
        let request = try choose(opened, output)
        var substituted: URL?
        var operations = EnvironmentExport.FileOperations()
        if truncationFails { operations.truncate = { _ in -1 } }
        let failure: EnvironmentExport.Failure = truncationFails ? .cleanup : .destination
        await #expect(throws: failure) {
            try await request.finish(.OK, url: output, operations: operations, afterStaging: {
                let names = try files.contentsOfDirectory(atPath: folder.path)
                let name = try #require(names.first)
                let stage = folder.appendingPathComponent(name, isDirectory: false)
                try files.moveItem(at: stage, to: moved)
                try foreign.write(to: stage)
                substituted = stage
            })
        }
        let other = try #require(substituted)
        let intact = try Data(contentsOf: other) == foreign
        let movedBytes = try Data(contentsOf: moved)
        let expected = truncationFails ? Data(source.utf8) : Data()
        let preserved = movedBytes == expected
        #expect(intact && preserved)
        #expect(!files.fileExists(atPath: output.path))
    }

    @Test(arguments: [false, true])
    func replacementCleanupFailureRestoresOrPreservesBothVersions(rollbackFails: Bool) async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let previous = Data("previous".utf8)
        try previous.write(to: output)
        let request = try choose(opened, output)
        var operations = EnvironmentExport.FileOperations()
        operations.removeDisplaced = { _, _ in -1 }
        if rollbackFails { operations.restore = { _, _, _ in -1 } }
        let failure: EnvironmentExport.Failure = rollbackFails ? .recovery : .write
        await #expect(throws: failure) {
            try await request.finish(.OK, url: output, operations: operations)
        }
        let names = try files.contentsOfDirectory(atPath: folder.path)
        if rollbackFails {
            try #require(names.count == 2)
            let name = try #require(names.first { $0 != output.lastPathComponent })
            let backup = folder.appendingPathComponent(name, isDirectory: false)
            let preservedOld = try Data(contentsOf: backup) == previous
            let preservedNew = try Data(contentsOf: output).elementsEqual(source.utf8)
            #expect(preservedOld && preservedNew)
            let mode = try run("stat", ["-f", "%Lp", output.path])
            #expect(mode == Data("600\n".utf8))
        } else {
            #expect(names == [".env"])
            let restored = try Data(contentsOf: output) == previous
            #expect(restored)
        }
        let message = failure.localizedDescription
        let safe = !message.contains(folder.path) && !message.contains(source)
        #expect(safe)
    }

    @Test(arguments: [false, true])
    func failedErasureIsReportedEvenAfterCancellationOrWriteFailure(writeFails: Bool) async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let previous = Data("previous".utf8)
        try previous.write(to: output)
        let request = try choose(opened, output)
        var operations = EnvironmentExport.FileOperations()
        operations.truncate = { _ in -1 }
        operations.removeStaged = { _, _ in -1 }
        if writeFails {
            let write = operations.write
            operations.write = { descriptor, bytes in
                try write(descriptor, bytes)
                throw EnvironmentExport.Failure.write
            }
        }
        await #expect(throws: EnvironmentExport.Failure.cleanup) {
            try await request.finish(.OK, url: output, operations: operations, afterStaging: {
                request.cancel()
            })
        }
        let intact = try Data(contentsOf: output) == previous
        #expect(intact)
        let names = try files.contentsOfDirectory(atPath: folder.path)
        try #require(names.count == 2)
        let name = try #require(names.first { $0 != output.lastPathComponent })
        let temporary = folder.appendingPathComponent(name, isDirectory: false)
        let residue = try Data(contentsOf: temporary).elementsEqual(source.utf8)
        #expect(residue)
        let mode = try run("stat", ["-f", "%Lp", temporary.path])
        #expect(mode == Data("600\n".utf8))
        let message = EnvironmentExport.Failure.cleanup.localizedDescription
        let safe = !message.contains(folder.path) && !message.contains(name) && !message.contains(source)
        #expect(safe)
    }

    enum PublicationRace: CaseIterable, Sendable {
        case newFile, replacement, beforeExchange, beforeRollback
    }

    @Test(arguments: PublicationRace.allCases)
    func publicationChecksBothNamesWithoutDestroyingInterveningFiles(race: PublicationRace) async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let other = folder.appendingPathComponent("other", isDirectory: false)
        let previous = Data("previous".utf8)
        let foreign = Data("other file".utf8)
        if race != .newFile { try previous.write(to: output) }
        try foreign.write(to: other)
        let request = try choose(opened, output)
        var operations = EnvironmentExport.FileOperations()
        let publish = operations.publish
        let swap = UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY)
        operations.publish = { directory, temporary, name, flags in
            if race == .beforeExchange {
                let changed = renameatx_np(directory, name, directory, "other", swap)
                #expect(changed == 0)
            }
            let result = publish(directory, temporary, name, flags)
            if result == 0 && (race == .newFile || race == .replacement) {
                let changed = renameatx_np(directory, name, directory, "other", swap)
                #expect(changed == 0)
            }
            return result
        }
        if race == .beforeRollback {
            operations.removeDisplaced = { directory, temporary in
                let changed = renameatx_np(directory, temporary, directory, "other", swap)
                #expect(changed == 0)
                return -1
            }
        }
        let failure: EnvironmentExport.Failure = switch race {
        case .newFile: .verification
        case .replacement, .beforeRollback: .recovery
        case .beforeExchange: .destination
        }
        await #expect(throws: failure) {
            try await request.finish(.OK, url: output, operations: operations)
        }
        let selectedBytes = try Data(contentsOf: output)
        let otherBytes = try Data(contentsOf: other)
        let selectedIntact = selectedBytes == (race == .beforeRollback ? Data(source.utf8) : foreign)
        let movedOriginal = race == .beforeExchange || race == .beforeRollback
        let otherIntact = otherBytes == (movedOriginal ? previous : Data(source.utf8))
        #expect(selectedIntact && otherIntact)
        let names = try files.contentsOfDirectory(atPath: folder.path)
        if race == .replacement || race == .beforeRollback {
            try #require(names.count == 3)
            let name = try #require(names.first { $0 != ".env" && $0 != "other" })
            let backup = folder.appendingPathComponent(name, isDirectory: false)
            let retained = try Data(contentsOf: backup) == (race == .replacement ? previous : foreign)
            #expect(retained)
        } else {
            #expect(names.sorted() == [".env", "other"])
        }
    }

    @Test(arguments: [false, true])
    func directorySwapAtPublicationWithdrawsOnlyTheOwnedFile(replacing: Bool) async throws {
        let fixture = try await Fixture(items: [note(source)])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = "fixture"
        let opened = try #require(open(fixture))
        let folder = try directory(fixture)
        let moved = try directory(fixture, named: "neighbor")
        let output = folder.appendingPathComponent(".env", isDirectory: false)
        let neighbor = moved.appendingPathComponent(".env", isDirectory: false)
        let previous = Data("previous".utf8)
        let foreign = Data("other file".utf8)
        if replacing { try previous.write(to: output) }
        try foreign.write(to: neighbor)
        let request = try choose(opened, output)
        var operations = EnvironmentExport.FileOperations()
        let publish = operations.publish
        operations.publish = { directory, temporary, name, flags in
            let result = publish(directory, temporary, name, flags)
            if result == 0 {
                let swapped = renamex_np(folder.path, moved.path, UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY))
                #expect(swapped == 0)
            }
            return result
        }
        await #expect(throws: EnvironmentExport.Failure.destination) {
            try await request.finish(.OK, url: output, operations: operations)
        }
        let intact = try Data(contentsOf: output) == foreign
        #expect(intact)
        #expect(try files.contentsOfDirectory(atPath: folder.path) == [".env"])
        let expected = replacing ? [".env"] : []
        #expect(try files.contentsOfDirectory(atPath: moved.path) == expected)
        if replacing {
            let restored = try Data(contentsOf: neighbor) == previous
            #expect(restored)
        }
    }
}
