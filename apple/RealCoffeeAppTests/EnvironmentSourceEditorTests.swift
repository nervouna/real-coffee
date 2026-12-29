import AppKit
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct EnvironmentSourceEditorTests {
    @MainActor
    private final class Fixture {
        let harness: TestStoreHarness
        let model: VaultSplitViewModel
        let input: EnvironmentSourceTextView
        let editor: ItemEditorSession
        let container: NSStackView

        init(_ source: String? = nil, name: String = "Sample", protected: Bool = false) async throws {
            let harness = TestStoreHarness.make()
            let model = VaultSplitViewModel()
            self.harness = harness
            self.model = model
            if let source {
                var item = TestFixtures.secureNote(
                    id: "original", name: name, notes: source,
                    fields: [
                        FfiVaultField(name: "Hidden", fieldType: .hidden, value: "Field", linkedId: nil),
                        FfiVaultField(name: nil, fieldType: .other(code: 17), value: "", linkedId: 6),
                    ],
                    folderId: "work", favorite: true
                )
                item.reprompt = protected ? 1 : nil
                item.collectionIds = ["group"]
                harness.engine.storedItems = [item]
            }
            _ = try await harness.store.signIn(
                baseUrl: "https://vault.invalid",
                email: "editor@example.invalid",
                masterPassword: UUID().uuidString
            )
            let store = harness.store
            if let item = store.items.first, source != nil {
                model.selectedItemId = item.id
                if protected {
                    model.repromptPassword = harness.engine.expectedMasterPassword
                    let verified = await model.submitRepromptPassword(for: item, store: store)
                    try #require(verified)
                }
                let began = model.beginEditing(item, store: store)
                try #require(began)
            } else {
                model.presentedEditorMode = .create(.secureNote)
            }
            let mode = try #require(model.presentedEditorMode)
            let session = ItemEditorSession(store: store, model: model, mode: mode) { _ in true }
            editor = session
            let input = EnvironmentSourceTextView(usingTextLayoutManager: false)
            self.input = input
            container = input.attach(to: session)
        }

        func cleanup() {
            input.detach()
            model.presentedEditorMode = nil
            harness.cleanup()
        }

        func checkSource(_ source: String) {
            let exactInput = input.string.utf8.elementsEqual(source.utf8)
            let exactDraft = editor.draft.notes.utf8.elementsEqual(source.utf8)
            #expect(exactInput)
            #expect(exactDraft)
        }

        func replace(_ range: NSRange, with value: String) {
            input.setSelectedRange(range)
            input.insertText(value, replacementRange: range)
        }

        func replaceAll(with value: String) {
            replace(NSRange(location: 0, length: input.string.utf16.count), with: value)
        }

        func checkColor(_ color: NSColor?, for token: String) throws {
            let layout = try #require(input.layoutManager)
            let range = (input.string as NSString).range(of: token, options: .literal)
            try #require(range.location != NSNotFound)
            let allMatch = (range.location..<NSMaxRange(range)).allSatisfy { index in
                let actual = layout.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil)
                return actual as? NSColor == color
            }
            #expect(allMatch)
        }

        func save() async throws -> FfiVaultItem {
            let write = try #require(editor.save())
            await write.value
            try #require(model.presentedEditorMode == nil)
            return try #require(model.selectedItem(in: harness.store))
        }
    }

    @Test(arguments: [false, true])
    func temporaryColorsRespectUtf8RangesInBothAppearances(dark: Bool) async throws {
        let source = "\u{FEFF}# 🫖\r\nexport HOST = \"雪☕\r\n# literal\" # tail\r\nPORT=8080\nHOST='two'"
        let f = try await Fixture(source)
        defer { f.cleanup() }
        let style: NSAppearance.Name = dark ? .darkAqua : .aqua
        f.container.appearance = NSAppearance(named: style)
        await f.input.highlighting?.value
        let appearance = f.input.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        #expect(appearance == style)
        f.checkSource(source)
        #expect(!f.editor.hasChanges)
        #expect(f.input.font?.isFixedPitch == true)
        try f.checkColor(.secondaryLabelColor, for: "# 🫖")
        try f.checkColor(.systemPurple, for: "export")
        try f.checkColor(.systemBlue, for: "HOST")
        try f.checkColor(.labelColor, for: "=")
        try f.checkColor(.systemBrown, for: "\"雪☕\r\n# literal\"")
        try f.checkColor(.secondaryLabelColor, for: "# tail")
        try f.checkColor(.systemTeal, for: "8080")
        try f.checkColor(.systemBrown, for: "'two'")
        let duplicate = f.input.diagnostics.stringValue == "Line 5 repeats a variable name."
        #expect(duplicate)
        #expect(!f.input.diagnostics.isHidden)
        #expect(f.input.undoManager?.canUndo == false)
        #expect(!f.input.isRichText)
        #expect(!f.input.isAutomaticQuoteSubstitutionEnabled)
        #expect(!f.input.isAutomaticDashSubstitutionEnabled)
        #expect(!f.input.isAutomaticTextReplacementEnabled)
        #expect(!f.input.isAutomaticSpellingCorrectionEnabled)
        #expect(!f.input.smartInsertDeleteEnabled)
    }

    @Test
    func unicodeInsertionAndDeletionKeepSelectionScrollAndFollowingRanges() async throws {
        let original = "# header\nKEY=alpha\nEND=beta\n" + String(repeating: "# filler\n", count: 50)
        let f = try await Fixture(original)
        defer { f.cleanup() }
        await f.input.highlighting?.value
        let insertion = "👩‍💻e\u{301}界"
        f.replace(NSRange(location: 2, length: 0), with: insertion)
        let expected = "# " + insertion + String(original.dropFirst(2))
        let inserted = NSRange(location: 2, length: insertion.utf16.count)
        let scroll = try #require(f.input.enclosingScrollView)
        f.container.frame = NSRect(x: 0, y: 0, width: 420, height: 168)
        f.container.layoutSubtreeIfNeeded()
        f.input.setSelectedRange(inserted)
        let layout = try #require(f.input.layoutManager)
        let text = try #require(f.input.textContainer)
        layout.ensureLayout(for: text)
        let height = layout.usedRect(for: text).height + 2 * f.input.textContainerInset.height
        f.input.setFrameSize(NSSize(width: scroll.contentSize.width, height: height))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 40))
        let origin = scroll.contentView.bounds.origin
        try #require(origin.y > 0)
        await f.input.highlighting?.value
        f.checkSource(expected)
        #expect(f.input.selectedRange() == inserted)
        #expect(scroll.contentView.bounds.origin == origin)
        try f.checkColor(.systemBlue, for: "END")
        f.input.deleteBackward(nil)
        await f.input.highlighting?.value
        f.checkSource(original)
        #expect(!f.editor.hasChanges)
        try f.checkColor(.systemTeal, for: "beta")
    }

    @Test
    func onlyCurrentSyntaxAndDiagnosticsSurviveRapidEdits() async throws {
        let f = try await Fixture("First note")
        defer { f.cleanup() }
        await f.input.highlighting?.value
        try f.checkColor(nil, for: "First")
        f.replaceAll(with: "ALPHA=value\nBAD-NAME=ignored")
        let stale = f.input.highlighting
        try #require(stale != nil)
        f.replaceAll(with: "NEXT=one\nNAME='unfinished")
        await stale?.value
        await f.input.highlighting?.value
        let warning = f.input.diagnostics.stringValue == "Line 2 has an unclosed quote."
        #expect(warning)
        try f.checkColor(.systemBlue, for: "NEXT")
        f.replaceAll(with: "NEXT=one\nNAME='valid'")
        await f.input.highlighting?.value
        #expect(f.input.diagnostics.isHidden)
        #expect(f.input.diagnostics.stringValue.isEmpty)
        try f.checkColor(.systemBrown, for: "'valid'")
        f.replaceAll(with: "# A heading\nProse again")
        await f.input.highlighting?.value
        try f.checkColor(nil, for: "# A heading")
        #expect(f.input.diagnostics.isHidden)
        f.checkSource("# A heading\nProse again")
    }

    @Test
    func everyDiagnosticUsesALineNumberWithoutEchoingSource() async throws {
        let source = "X=one\nX=two\nprose\nNO-NAME=value\nKEY='closed'extra\nBAD='unfinished"
        let f = try await Fixture(source)
        defer { f.cleanup() }
        await f.input.highlighting?.value
        let expected = [
            "Line 2 repeats a variable name.",
            "Line 3 needs an assignment.",
            "Line 4 has an invalid variable name.",
            "Line 5 has extra text after the closing quote.",
            "Line 6 has an unclosed quote.",
        ].joined(separator: "\n")
        let messages = f.input.diagnostics.stringValue == expected && f.input.diagnostics.toolTip == expected
        #expect(messages)
        f.checkSource(source)
        try f.checkColor(.systemBlue, for: "X")
    }

    @Test
    func markedTextSurvivesSynchronizationAndFinishesAtTheCaret() async throws {
        let f = try await Fixture("NAME=\nNEXT=two")
        defer { f.cleanup() }
        let position = NSRange(location: 5, length: 0)
        f.input.setSelectedRange(position)
        f.input.setMarkedText("cha", selectedRange: NSRange(location: 3, length: 0), replacementRange: position)
        try #require(f.input.hasMarkedText())
        #expect(f.editor.save() == nil)
        let mark = f.input.markedRange()
        let selection = f.input.selectedRange()
        f.input.synchronize(enabled: true)
        await f.input.highlighting?.value
        #expect(f.input.markedRange() == mark)
        #expect(f.input.selectedRange() == selection)
        f.input.insertText("茶", replacementRange: NSRange(location: NSNotFound, length: 0))
        f.input.unmarkText()
        await f.input.highlighting?.value
        #expect(!f.input.hasMarkedText())
        #expect(f.input.selectedRange() == NSRange(location: 6, length: 0))
        f.checkSource("NAME=茶\nNEXT=two")
        try f.checkColor(.systemTeal, for: "茶")
        try f.checkColor(.systemBlue, for: "NEXT")
    }

    @Test
    func plainTextPasteUndoAndRedoPreserveEveryByteInANewDraft() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.editor.draft.name = "New note"
        let pasted = "\u{FEFF}# café\r\nA='one'\r\nB=\u{24}{A}   \nEMPTY="
        let board = f.harness.pasteboard
        board.clearContents()
        try #require(board.setString(pasted, forType: .string))
        let before = board.changeCount
        f.input.setSelectedRange(NSRange(location: 0, length: 0))
        let history = try #require(f.input.undoManager)
        history.groupsByEvent = false
        history.beginUndoGrouping()
        let inserted = f.input.readSelection(from: board, type: .string)
        f.input.breakUndoCoalescing()
        history.endUndoGrouping()
        try #require(inserted)
        await f.input.highlighting?.value
        f.checkSource(pasted)
        #expect(f.input.selectedRange().location == pasted.utf16.count)
        try #require(history.canUndo)
        history.undo()
        await f.input.highlighting?.value
        f.checkSource("")
        try #require(history.canRedo)
        history.redo()
        await f.input.highlighting?.value
        f.checkSource(pasted)
        #expect(board.changeCount == before)
        let saved = try await f.save()
        let exact = saved.notes?.utf8.elementsEqual(pasted.utf8) == true
        #expect(exact)
    }

    @Test
    func unchangedAndTitleOnlyWritesKeepBodyAndMetadata() async throws {
        let fixtures = [
            "\u{FEFF}export X=1\r\nX=\"two\r\nlines\"  \r\n",
            "X='e\u{301}'  \n# note\n",
            "X=1   ",
            "\t  \r\n",
            "",
        ]
        for source in fixtures {
            for editTitle in [false, true] {
                let f = try await Fixture(source, protected: true)
                defer { f.cleanup() }
                let original = try #require(f.editor.draft.existingItem)
                await f.input.highlighting?.value
                if editTitle { f.editor.draft.name = "Renamed" }
                let saved = try await f.save()
                let exact = saved.notes?.utf8.elementsEqual(source.utf8) == true
                let metadata = saved.fields == original.fields && saved.folderId == original.folderId
                    && saved.favorite == original.favorite && saved.reprompt == original.reprompt
                    && saved.organizationId == original.organizationId && saved.collectionIds == original.collectionIds
                    && saved.secureNote == original.secureNote
                #expect(exact)
                #expect(metadata)
                #expect(saved.name == (editTitle ? "Renamed" : original.name))
            }
        }
    }

    @Test(arguments: [false, true])
    func sourceEditsPreserveUnchangedTitleBytesAndTrimRenames(rename: Bool) async throws {
        let original = " \tCafe\u{301}  "
        let f = try await Fixture("X=1", name: original)
        defer { f.cleanup() }
        let edited = "X=2  \r\n"
        f.replaceAll(with: edited)
        if rename { f.editor.draft.name = " \tCaf\u{e9}  " }
        let saved = try await f.save()
        let expected = rename ? "Caf\u{e9}" : original
        let exactTitle = saved.name.utf8.elementsEqual(expected.utf8)
        let exactBody = saved.notes?.utf8.elementsEqual(edited.utf8) == true
        #expect(exactTitle)
        #expect(exactBody)
    }

    @Test
    func canonicallyEqualEditingStillCommitsDifferentUtf8Bytes() async throws {
        let original = "LABEL=Caf\u{e9}\r\nX=1"
        let edited = "LABEL=Cafe\u{301}\r\nX=1"
        let f = try await Fixture(original)
        defer { f.cleanup() }
        let sameCharacters = original == edited
        try #require(sameCharacters)
        let range = (original as NSString).range(of: "\u{e9}")
        f.replace(range, with: "e\u{301}")
        await f.input.highlighting?.value
        f.checkSource(edited)
        #expect(f.editor.hasChanges)
        try f.checkColor(.systemBlue, for: "X")
        let saved = try await f.save()
        let exact = saved.notes?.utf8.elementsEqual(edited.utf8) == true
        #expect(exact)
    }

    @Test
    func oneTargetedEditReopensWithFreshMaskedRows() async throws {
        let original = "\u{FEFF}# 茶\r\nexport PORT = \"080\"  # port\r\nEND=\u{24}{PORT}\n"
        let f = try await Fixture(original)
        defer { f.cleanup() }
        let range = (original as NSString).range(of: "080")
        f.replace(range, with: "443")
        let edited = original.replacingOccurrences(of: "080", with: "443")
        f.checkSource(edited)
        let saved = try await f.save()
        let exact = saved.notes?.utf8.elementsEqual(edited.utf8) == true
        #expect(exact)
        let store = f.harness.store
        let access = VaultDetailAccess(store: store, model: f.model, id: saved.id)
        let content = ItemNotesContent.make(for: access, store: store, model: f.model)
        guard case .environment(let note) = content else {
            Issue.record("Expected a configuration")
            return
        }
        #expect(note.rows.map(\.id) == [2, 3])
        #expect(note.rows.allSatisfy { $0.value == nil })
        #expect(note.toggle(2))
        let changed = note.rows.first?.value == "443"
        #expect(changed)
    }

    @Test
    func invalidAndWhitespaceSourceCanStillBeSavedAsOrdinaryNotes() async throws {
        for body in ["FIRST=true\nbad line\n", "  \r\n\t"] {
            let f = try await Fixture("BEFORE=ok")
            defer { f.cleanup() }
            f.replaceAll(with: body)
            let saved = try await f.save()
            let exact = saved.notes?.utf8.elementsEqual(body.utf8) == true
            #expect(exact)
            let store = f.harness.store
            let access = VaultDetailAccess(store: store, model: f.model, id: saved.id)
            let content = ItemNotesContent.make(for: access, store: store, model: f.model)
            guard case .plain(let text) = content else {
                Issue.record("Expected an ordinary note")
                return
            }
            let plain = text.utf8.elementsEqual(body.utf8)
            #expect(plain)
        }
    }

    @Test(arguments: [false, true])
    func switchingTypeKeepsTheDraftUntilDiscardOrLock(lock: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let source = "X=1\r\nX=2"
        f.replaceAll(with: source)
        let pending = f.input.highlighting
        try #require(pending != nil)
        f.editor.draft.cipherType = .login
        f.input.synchronize(enabled: true)
        #expect(f.editor.draft.cipherType == .login)
        let preserved = f.editor.draft.notes.utf8.elementsEqual(source.utf8)
        #expect(preserved)
        if lock {
            await f.editor.lock()
        } else {
            f.editor.cancel()
            let prompt = try #require(f.editor.confirmation)
            f.editor.discard(prompt)
        }
        await pending?.value
        #expect(f.editor.draft.isClosed)
        f.checkSource("")
        let diagnosticsCleared = f.input.diagnostics.stringValue.isEmpty
        let noWrites = f.harness.engine.createdNewItems.isEmpty
        #expect(diagnosticsCleared)
        #expect(f.input.undoManager?.canUndo == false)
        #expect(!f.input.isEditable)
        #expect(noWrites)
    }

    @Test
    func cancelLockReplacementAndStoreSwitchRetirePendingColorsAndUndo() async throws {
        for interruption in ["discard", "lock", "replacement", "switch"] {
            let f = try await Fixture("KEY=initial")
            defer { f.cleanup() }
            f.replaceAll(with: "KEY=changed\nKEY=duplicate")
            let pending = f.input.highlighting
            switch interruption {
            case "discard":
                f.editor.cancel()
                let prompt = try #require(f.editor.confirmation)
                f.editor.discard(prompt)
            case "lock":
                await f.editor.lock()
            case "replacement":
                f.model.presentedEditorMode = .create(.secureNote)
            default:
                let other = TestStoreHarness.make()
                defer { other.cleanup() }
                f.editor.draft.bind(to: other.store)
                f.editor.stateChanged()
            }
            await pending?.value
            f.input.synchronize(enabled: true)
            #expect(f.editor.draft.isClosed)
            #expect(f.editor.draft.notes.isEmpty)
            #expect(f.input.string.isEmpty)
            #expect(f.input.diagnostics.stringValue.isEmpty)
            #expect(f.input.undoManager?.canUndo == false)
            #expect(!f.input.isEditable)
            let original = f.harness.engine.storedItems.first?.notes == "KEY=initial"
            #expect(original)
        }
    }

    @Test
    func replacingTheTextViewInvalidatesTheOldViewAndItsPendingWork() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let initial = "EXAMPLE='\u{24}{REFERENCE}'\r\n"
        f.editor.draft.notes = initial
        f.input.synchronize(enabled: true)
        let pending = f.input.highlighting
        let other = EnvironmentSourceTextView(usingTextLayoutManager: false)
        let container = other.attach(to: f.editor)
        defer { other.detach() }
        await pending?.value
        await other.highlighting?.value
        #expect(f.input.string.isEmpty)
        #expect(!f.input.isEditable)
        #expect(f.input.diagnostics.isHidden)
        #expect(other.isDescendant(of: container))
        let exact = other.string.utf8.elementsEqual(initial.utf8)
        #expect(exact)
        #expect(other.font?.isFixedPitch == true)
        let board = f.harness.pasteboard
        board.clearContents()
        try #require(board.setString("NEW=body", forType: .string))
        #expect(!f.input.readSelection(from: board, type: .string))
        f.input.synchronize(enabled: true)
        #expect(f.editor.sourceEditor === other)
        let untouched = f.editor.draft.notes.utf8.elementsEqual(initial.utf8)
        #expect(untouched)
    }

    @Test
    func losingApprovalHidesTheEditorWithoutLosingUnsavedText() async throws {
        let f = try await Fixture("KEY=old", protected: true)
        defer { f.cleanup() }
        f.replaceAll(with: "KEY=unsaved")
        let pending = f.input.highlighting
        f.harness.engine.storedItems[0].notes = "KEY=updated"
        try f.harness.store.reloadItemsFromSharedStorage()
        f.editor.stateChanged()
        await pending?.value
        f.input.synchronize(enabled: true)
        #expect(f.editor.draftState == .requiresVerification)
        #expect(f.input.string.isEmpty)
        #expect(f.input.undoManager?.canUndo == false)
        let preserved = f.editor.draft.notes == "KEY=unsaved"
        #expect(preserved)
        #expect(f.editor.save() == nil)
    }
}
