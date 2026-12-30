import Observation
import RealCoffeeKit
import Testing
import UIKit
@testable import RealCoffeeiOS

@Suite(.serialized)
@MainActor
struct iOSEnvironmentSourceTests {
    private let document = "\u{FEFF}# 🫖\r\nexport HOST = \"雪☕\r\n# literal\" # tail\r\nPORT=8080\nHOST='two'  "

    private func open(_ harness: iOSTestStoreHarness, text: String, protected: Bool = false) async throws -> iOSDetailAccess {
        var item = iOSTestFixtures.secureNote(
            id: "config", name: "Project", notes: text,
            fields: [
                FfiVaultField(name: "Team", fieldType: .text, value: "Example", linkedId: nil),
                FfiVaultField(name: nil, fieldType: .other(code: 17), value: "", linkedId: 42),
            ],
            folderId: "work", favorite: true
        )
        item.reprompt = protected ? 1 : nil
        item.revisionDate = "2026-12-20T00:00:00Z"
        item.collectionIds = ["group"]
        harness.engine.storedItems = [item, iOSTestFixtures.login(id: "other", name: "Other")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example", email: "test@example.invalid", masterPassword: UUID().uuidString
        )
        let model = VaultSplitViewModel()
        model.openVaultItemId = item.id
        model.openItemDetail(id: item.id)
        let access = iOSDetailAccess(store: harness.store, splitViewModel: model, item: item, showsVaultItem: true)
        return try #require(access)
    }

    private func input(_ source: iOSEnvironmentSource, width: CGFloat = 320) -> iOSEnvironmentTextView {
        let view = iOSEnvironmentTextView(frame: CGRect(x: 0, y: 0, width: width, height: 400), textContainer: nil)
        view.attach(to: source)
        return view
    }

    private func check(_ text: String, in view: iOSEnvironmentTextView, source: iOSEnvironmentSource) {
        let fieldMatches = view.text.utf8.elementsEqual(text.utf8)
        let documentMatches = source.text?.utf8.elementsEqual(text.utf8) == true
        #expect(fieldMatches)
        #expect(documentMatches)
    }

    @Test
    func highlightingUsesTheParsersUTF8RangesEvenWithMultilineValues() {
        for prefix in ["", "# é\n", "# e\u{301}🧉\r\n"] {
            let text = prefix + document.replacingOccurrences(of: "\u{FEFF}", with: "")
            let syntax = iOSEnvironmentSyntax(text)
            func tokens(_ role: iOSEnvironmentSyntax.Role) -> [String] {
                syntax.spans.filter { $0.role == role }.map { (text as NSString).substring(with: $0.range) }
            }
            let exact = tokens(.prefix) == ["export"]
                && tokens(.key) == ["HOST", "PORT", "HOST"]
                && tokens(.separator) == ["=", "=", "="]
                && tokens(.quote) == ["\"", "\"", "'", "'"]
                && tokens(.value) == ["雪☕\r\n# literal", "8080", "two"]
                && tokens(.comment).suffix(2) == ["# 🫖", "# tail"]
            #expect(exact)
            #expect(syntax.lineStarts.count == (prefix.isEmpty ? 5 : 6))
            let line = prefix.isEmpty ? 5 : 6
            #expect(syntax.diagnostics == ["Line \(line) repeats a variable name."])
        }
    }

    @Test
    func diagnosticsFollowCorrectionsWithoutEchoingTheDocument() {
        let broken = "NAME=one\nNAME=next\n9INVALID=private\nexport VALUE='still private"
        let syntax = iOSEnvironmentSyntax(broken)
        #expect(syntax.diagnostics == [
            "Line 2 repeats a variable name.",
            "Line 3 has an invalid variable name.",
            "Line 4 has an unclosed quote.",
        ])
        #expect(syntax.spans.filter { $0.role == .key }.count == 2)
        let corrected = iOSEnvironmentSyntax("NAME=one\nVALUE='fixed'\n")
        #expect(corrected.diagnostics.isEmpty)
        #expect(corrected.lineStarts == [0, 9, 23])
        let ordinary = iOSEnvironmentSyntax("A sentence.\n# Plain text")
        #expect(ordinary.spans.isEmpty)
        #expect(ordinary.diagnostics.isEmpty)
    }

    @Test(arguments: [false, true])
    func realTextKitRenderingKeepsLogicalLinesAcrossSoftWraps(dark: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let first = "FIRST=" + String(repeating: "M", count: 46)
        let body = first + "\r\nSECOND=二\n"
        let detail = try await open(harness, text: body)
        let source = try #require(iOSEnvironmentSource(detail: detail, editing: false))
        defer { source.close() }
        let view = input(source, width: 192)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.addSubview(view)
        window.isHidden = false
        await view.highlighting?.value
        view.layoutIfNeeded()
        check(body, in: view, source: source)
        #expect(!view.isEditable)
        #expect(view.traitCollection.userInterfaceStyle == (dark ? UIUserInterfaceStyle.dark : .light))
        #expect(view.font?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true)
        #expect(view.textContainer.lineBreakMode == .byCharWrapping)
        #expect(Set(view.numbers.keys) == [1, 2, 3])
        let one = try #require(view.numbers[1])
        let two = try #require(view.numbers[2])
        let font = try #require(view.font)
        #expect(two.frame.minY - one.frame.minY > font.lineHeight * 2)
        let manager = try #require(view.textLayoutManager)
        let origin = try #require(manager.textContentManager?.documentRange.location)
        var colored = false
        manager.enumerateRenderingAttributes(from: origin, reverse: false) { _, attributes, _ in
            if attributes[.foregroundColor] as? UIColor == .systemBlue { colored = true }
            return true
        }
        #expect(colored)
        #expect(view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor != .systemBlue)
        #expect(view.undoManager?.canUndo == false)
        #expect(source.beginEditing())
        #expect(view.text.isEmpty)
        let editor = input(source)
        #expect(editor.isEditable)
        check(body, in: editor, source: source)
    }

    @Test
    func markedInputAndUndoRemainNativeWhenTheDocumentIsRecolored() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, text: "KEY=")
        let source = try #require(iOSEnvironmentSource(detail: detail, editing: true))
        defer { source.close() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let host = UIViewController()
        window.rootViewController = host
        let view = input(source)
        host.view.addSubview(view)
        window.makeKeyAndVisible()
        try #require(view.becomeFirstResponder())
        #expect(view.autocorrectionType == .no)
        #expect(view.autocapitalizationType == .none)
        #expect(view.smartQuotesType == .no)
        #expect(view.smartDashesType == .no)
        #expect(view.smartInsertDeleteType == .no)
        #expect(view.inlinePredictionType == .no)
        view.selectedRange = NSRange(location: 4, length: 0)
        view.setMarkedText("茶", selectedRange: NSRange(location: 1, length: 0))
        let marked = try #require(view.markedTextRange)
        view.synchronize(enabled: true)
        #expect(view.markedTextRange != nil)
        #expect(view.offset(from: marked.start, to: marked.end) == 1)
        view.unmarkText()
        await view.highlighting?.value
        check("KEY=茶", in: view, source: source)
        let undo = try #require(view.undoManager)
        view.selectedRange = NSRange(location: 5, length: 0)
        view.insertText("🧉")
        let selection = view.selectedRange
        await view.highlighting?.value
        check("KEY=茶🧉", in: view, source: source)
        #expect(selection == NSRange(location: 7, length: 0))
        #expect(view.selectedRange == selection)
        #expect(undo.canUndo)
        undo.undo()
        await view.highlighting?.value
        let changed = !view.text.utf8.elementsEqual("KEY=茶🧉".utf8)
        #expect(changed)
        #expect(undo.canRedo)
        undo.redo()
        await view.highlighting?.value
        check("KEY=茶🧉", in: view, source: source)
    }

    private func withInputWindow(_ body: @MainActor (UIView) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await body(host.view)
    }

    private func mount(
        _ source: iOSEnvironmentSource, in host: UIView, replacing old: UIStackView? = nil, dismantleFirst: Bool = false
    ) -> UIStackView {
        if let old, dismantleFirst { iOSEnvironmentInput.dismantleUIView(old, coordinator: ()) }
        let stack = iOSEnvironmentInput(source: source, expanded: source.expandsNotes).makeStack()
        stack.frame = host.bounds
        host.addSubview(stack)
        if let field = source.input, field.superview === stack { field.synchronize(enabled: true) }
        stack.layoutIfNeeded()
        if let old, !dismantleFirst { iOSEnvironmentInput.dismantleUIView(old, coordinator: ()) }
        old?.removeFromSuperview()
        return stack
    }

    @Test(arguments: [false, true], [false, true])
    func nativeUndoAndSelectionSurviveExpandingAndReturning(creating: Bool, dismantleFirst: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let original = "Plain note"
        let detail = try await open(harness, text: original)
        let item = try #require(detail.item)
        let mode = creating ? ItemEditorMode.create(.secureNote) : .edit(item, access: detail.scope)
        if creating { mode.draft.notes = original }
        let source = iOSEnvironmentSource(store: harness.store, mode: mode)
        defer { source.close() }
        try await withInputWindow { host in
            let inline = mount(source, in: host)
            let field = try #require(source.input)
            let history = try #require(field.undoManager)
            try #require(field.becomeFirstResponder())
            field.selectedRange = NSRange(location: 1, length: 0)
            let edited = "P茶lain note"
            if creating {
                field.insertText("茶")
                await field.highlighting?.value
                check(edited, in: field, source: source)
                #expect(history.canUndo)
            }
            let firstSelection = field.selectedRange
            source.expandsNotes = true
            let full = mount(source, in: host, replacing: inline, dismantleFirst: dismantleFirst)
            let stale = iOSEnvironmentInput(source: source).makeStack()
            #expect(stale.arrangedSubviews.isEmpty)
            let expanded = field.superview === full && source.input === field && field.undoManager === history
            try #require(expanded)
            try #require(field.becomeFirstResponder())
            let expandedSelectionMatches = field.selectedRange == firstSelection
            #expect(expandedSelectionMatches)
            if creating {
                history.undo()
                await field.highlighting?.value
                check(original, in: field, source: source)
                #expect(history.canRedo)
            } else {
                field.insertText("茶")
                await field.highlighting?.value
                check(edited, in: field, source: source)
                #expect(history.canUndo)
            }
            let secondSelection = field.selectedRange
            source.expandsNotes = false
            let returned = mount(source, in: host, replacing: full, dismantleFirst: dismantleFirst)
            let restored = field.superview === returned && source.input === field && field.undoManager === history
            try #require(restored)
            try #require(field.becomeFirstResponder())
            let returnedSelectionMatches = field.selectedRange == secondSelection
            #expect(returnedSelectionMatches)
            if !creating {
                #expect(history.canUndo)
                history.undo()
                await field.highlighting?.value
                check(original, in: field, source: source)
            }
            #expect(history.canRedo)
            history.redo()
            await field.highlighting?.value
            check(edited, in: field, source: source)
            iOSEnvironmentInput.dismantleUIView(returned, coordinator: ())
            let released = source.input == nil && field.text.isEmpty && !history.canUndo && !history.canRedo
            #expect(released)
        }
        #expect(detail.isCurrent)
    }

    enum TransferInterruption: CaseIterable, Sendable {
        case cancel, typeChange, lock, session, revision, verification
    }

    @Test(arguments: TransferInterruption.allCases)
    func interruptedTransferCannotReattachTextHistoryOrCallbacks(_ interruption: TransferInterruption) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, text: "Plain note", protected: interruption == .verification)
        let item = try #require(detail.item)
        let store = harness.store
        let model = detail.splitViewModel
        if interruption == .verification {
            model.repromptPassword = harness.engine.expectedMasterPassword
            let accepted = await model.submitRepromptPassword(for: item, store: store)
            try #require(accepted)
        }
        let mode = interruption == .typeChange ? ItemEditorMode.create(.secureNote) : .edit(item, access: detail.scope)
        let source = iOSEnvironmentSource(store: store, mode: mode)
        defer { source.close() }
        try await withInputWindow { host in
            let inline = mount(source, in: host)
            let field = try #require(source.input)
            try #require(field.becomeFirstResponder())
            field.insertText("a")
            let history = try #require(field.undoManager)
            let render = try #require(field.highlighting)
            source.expandsNotes = true
            iOSEnvironmentInput.dismantleUIView(inline, coordinator: ())
            try #require(history.canUndo)
            switch interruption {
            case .cancel:
                #expect(source.cancel())
            case .typeChange:
                mode.draft.cipherType = .login
            case .lock, .session:
                try await store.lock()
                if interruption == .session { try await store.unlockWithPassword(harness.engine.expectedMasterPassword) }
            case .revision:
                harness.engine.storedItems[0].notes = "Changed"
                try store.reloadItemsFromSharedStorage()
            case .verification:
                model.endDetailReveal()
            }
            let late = mount(source, in: host)
            let retired = source.input == nil && field.delegate == nil && field.highlighting == nil
            let cleared = field.text.isEmpty && !history.canUndo && !history.canRedo
            #expect(retired)
            #expect(cleared)
            #expect(late.arrangedSubviews.isEmpty)
            await render.value
            field.textViewDidChange(field)
            let stillEmpty = field.text.isEmpty && field.numbers.isEmpty && field.notices.isHidden
            #expect(stillEmpty)
        }
    }

    @Test
    func replacingAnInputOrEditingAgainRetiresPendingSyntax() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await open(harness, text: document)
        let mode = ItemEditorMode.create(.secureNote)
        mode.draft.notes = "BROKEN='"
        let source = iOSEnvironmentSource(store: harness.store, mode: mode)
        defer { source.close() }
        let first = input(source)
        let prior = try #require(first.highlighting)
        let second = input(source)
        let outdated = try #require(second.highlighting)
        let body = document + "\r\n" + String(repeating: "KEY=1\r\n", count: 50)
        second.text = body
        second.textViewDidChange(second)
        second.layoutIfNeeded()
        second.selectedRange = NSRange(location: 0, length: 0)
        second.contentOffset.y = 30
        let offset = second.contentOffset
        first.textViewDidChange(first)
        await prior.value
        await outdated.value
        await second.highlighting?.value
        #expect(first.text.isEmpty)
        #expect(first.notices.isHidden)
        #expect(second.selectedRange.location == 0)
        #expect(second.contentOffset == offset)
        #expect(second.notices.text?.contains("unclosed") == false)
        check(body, in: second, source: source)
        mode.draft.notes = "Plain prose"
        second.synchronize(enabled: true)
        await second.highlighting?.value
        #expect(second.notices.isHidden)
        check("Plain prose", in: second, source: source)
    }

    @Test(arguments: [false, true])
    func untouchedAndTitleOnlySavesPreserveSourceBytesAndMetadata(rename: Bool) async throws {
        for body in [document, "KEY=🌿\n", "A=\r\nB=x  \r\n", "A=e\u{301} ", "A=''"] {
            let harness = iOSTestStoreHarness.make()
            defer { harness.cleanup() }
            let detail = try await open(harness, text: body)
            let original = try #require(detail.item)
            let source = try #require(iOSEnvironmentSource(detail: detail, editing: true))
            defer { source.close() }
            let draft = try #require(source.mode?.draft)
            let field = input(source)
            await field.highlighting?.value
            check(body, in: field, source: source)
            if rename { draft.name = "Updated" }
            var dismissals = 0
            let save = try #require(source.submit(onSaved: nil) { dismissals += 1 })
            await save.value
            #expect(dismissals == 1)
            let saved = try #require(harness.store.items.first)
            let exact = saved.notes?.utf8.elementsEqual(body.utf8) == true
            #expect(exact)
            #expect(saved.name == (rename ? "Updated" : original.name))
            #expect(saved.folderId == original.folderId)
            #expect(saved.reprompt == original.reprompt)
            #expect(saved.favorite == original.favorite)
            #expect(saved.collectionIds == original.collectionIds)
            #expect(saved.fields == original.fields)
        }
    }

    @Test
    func editingOneValuePublishesTheExactChangeAndReopensMasked() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, text: document)
        let source = try #require(iOSEnvironmentSource(detail: detail, editing: true))
        defer { source.close() }
        let view = input(source)
        let range = (document as NSString).range(of: "8080")
        view.textStorage.replaceCharacters(in: range, with: "8081")
        view.textViewDidChange(view)
        let save = try #require(source.submit(onSaved: nil) {})
        await save.value
        #expect(source.text == nil)
        let expected = document.replacingOccurrences(of: "8080", with: "8081")
        let exact = harness.store.items.first?.notes?.utf8.elementsEqual(expected.utf8) == true
        #expect(exact)
        let next = iOSDetailAccess(
            store: harness.store, splitViewModel: detail.splitViewModel, itemId: "config", showsVaultItem: true
        )
        let reopened = try #require(next)
        guard case .environment(let note) = reopened.notesContent() else {
            Issue.record("Expected a valid configuration")
            return
        }
        #expect(note.rows.map(\.id) == [2, 4, 5])
        #expect(note.rows.allSatisfy { $0.value == nil })
        #expect(note.toggle(4))
        let edited = note.rows[1].value == "8081"
        #expect(edited)
    }

    @Test
    func pastedAndTemporarilyInvalidBodiesUseOneSecureNoteDraft() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let ordinary = try await open(harness, text: "Plain prose")
        #expect(iOSEnvironmentSource(detail: ordinary, editing: false) == nil)
        let mode = ItemEditorMode.create(.secureNote)
        mode.draft.name = "Imported"
        mode.draft.notes = document
        let source = iOSEnvironmentSource(store: harness.store, mode: mode)
        defer { source.close() }
        let field = input(source)
        await field.highlighting?.value
        check(document, in: field, source: source)
        let invalid = document + "\r\nINVALID='"
        field.text = invalid
        field.textViewDidChange(field)
        await field.highlighting?.value
        #expect(field.notices.text?.contains("Line 6") == true)
        let save = try #require(source.submit(onSaved: nil) {})
        await save.value
        let saved = try #require(harness.store.items.last)
        let exact = saved.notes?.utf8.elementsEqual(invalid.utf8) == true
        #expect(exact)
        #expect(saved.cipherType == .secureNote)
        #expect(saved.fields.isEmpty)
        #expect(analyzeDotenv(source: invalid).kind == .invalid)
    }

    @Test
    func cancelCannotOvertakeASubmittedSourceSave() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, text: document)
        let source = try #require(iOSEnvironmentSource(detail: detail, editing: true))
        defer { source.close() }
        let draft = try #require(source.mode?.draft)
        let edited = document + "\nNEXT=one"
        draft.notes = edited
        var dismissals = 0
        let save = try #require(source.submit(onSaved: nil) { dismissals += 1 })
        #expect(!draft.isSaving)
        #expect(!source.canCancel)
        #expect(!source.cancel())
        #expect(!source.isClosed)
        await save.value
        #expect(dismissals == 1)
        let persisted = harness.engine.storedItems.first?.notes?.utf8.elementsEqual(edited.utf8) == true
        #expect(persisted)
    }

    @Test(arguments: [false, true])
    func secureNoteWriteBlocksUserCancellationButAllowsForcedClosure(forceClose: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await open(harness, text: document)
        let store = harness.store
        let mode = ItemEditorMode.create(.secureNote)
        let draft = mode.draft
        draft.name = "New"
        draft.notes = "Ordinary note"
        let source = iOSEnvironmentSource(store: store, mode: mode)
        defer { source.close() }
        await confirmation { published in
            _ = withObservationTracking {
                store.items
            } onChange: {
                MainActor.assumeIsolated {
                    published()
                    #expect(draft.isSaving)
                    #expect(!source.submitting)
                    #expect(!source.canCancel)
                    #expect(!source.cancel())
                    #expect(!source.isClosed)
                    if forceClose {
                        source.close()
                        #expect(source.isClosed)
                        let cleared = draft.notes.isEmpty
                        #expect(cleared)
                    }
                }
            }
            let saved = await draft.saveIfCurrent(access: nil, store: store) != nil
            #expect(saved != forceClose)
        }
    }

    @Test(arguments: [false, true])
    func cancelDiscardsEditsBeforeSubmissionAndAfterFailure(attemptSave: Bool) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, text: document)
        let source = try #require(iOSEnvironmentSource(detail: detail, editing: true))
        defer { source.close() }
        let draft = try #require(source.mode?.draft)
        draft.notes = "DRAFT=changed"
        if attemptSave {
            draft.name = ""
            let save = try #require(source.submit(onSaved: nil) { Issue.record("Unexpected dismissal") })
            await save.value
            let failed = draft.errorMessage != nil
            #expect(failed)
            #expect(source.isEditable)
        }
        #expect(source.canCancel)
        #expect(source.cancel())
        #expect(!source.cancel())
        let cleared = draft.notes.isEmpty && source.text == nil
        #expect(cleared)
        let delayed = source.submit(onSaved: nil, dismiss: {})
        #expect(delayed == nil)
        await delayed?.value
        let unchanged = harness.engine.storedItems.first?.notes?.utf8.elementsEqual(document.utf8) == true
        #expect(unchanged)
    }

    enum Interruption: CaseIterable, Sendable {
        case cancel, lock, signOut, navigation, selection, replacement, harmlessMetadata
    }

    @Test(arguments: Interruption.allCases)
    func staleSourceCannotRenderEditOrSaveAfterInterruption(_ interruption: Interruption) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(harness, text: document, protected: true)
        let store = harness.store
        let model = detail.splitViewModel
        let item = try #require(detail.item)
        #expect(iOSEnvironmentSource(detail: detail, editing: false) == nil)
        #expect(iOSEnvironmentSource(detail: detail, editing: true) == nil)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let accepted = await model.submitRepromptPassword(for: item, store: store)
        try #require(accepted)
        let reader = try #require(iOSEnvironmentSource(detail: detail, editing: false))
        let editor = try #require(iOSEnvironmentSource(detail: detail, editing: true))
        defer {
            reader.close()
            editor.close()
        }
        let original = input(reader)
        let changed = input(editor)
        changed.text = "DRAFT=changed"
        changed.textViewDidChange(changed)
        let render = try #require(changed.highlighting)
        var callbacks = 0
        let save = try #require(editor.submit(onSaved: { _ in callbacks += 1 }) { callbacks += 1 })
        switch interruption {
        case .cancel:
            reader.close()
            editor.close()
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .signOut:
            try await store.signOut()
        case .navigation:
            model.openVaultItemId = "other"
            model.openVaultItemId = item.id
        case .selection:
            model.selectedItemId = "other"
            model.selectedItemId = item.id
        case .replacement:
            harness.engine.storedItems[0].notes = "KEY=new"
            try store.reloadItemsFromSharedStorage()
        case .harmlessMetadata:
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        }
        await render.value
        await save.value
        original.synchronize(enabled: true)
        changed.synchronize(enabled: true)
        #expect(callbacks == 0)
        #expect(!reader.beginEditing())
        #expect(editor.submit(onSaved: nil, dismiss: {}) == nil)
        #expect(original.text.isEmpty)
        #expect(changed.text.isEmpty)
        #expect(changed.undoManager?.canUndo == false)
        #expect(changed.notices.isHidden)
        #expect(reader.text == nil)
        #expect(editor.text == nil)
        let savedDraft = harness.engine.storedItems.contains { $0.notes == "DRAFT=changed" }
        #expect(!savedDraft)
        #expect(harness.pasteboard.string == nil)
    }
}
