import AppKit
import RealCoffeeKit

private extension CommandStep {
    func reached(_ other: Self) -> Bool {
        self == other || Self.allCases.prefix { $0 != self }.contains(other)
    }
}

extension CommandFixture {
    func observed(_ step: CommandStep, main: NSWindow, key: NSWindow) -> Bool {
        guard model.errorMessage == nil, !model.isVerifyingReprompt, !model.isGeneratorPresented,
              !model.listSelection.isMultiple, !store.syncInProgress,
              engine.verifyMasterPasswordCallCount == 0, engine.sshPrivateKeyCallCount == 0 else { return false }
        if step == .locked {
            return store.status == .locked && engine.status() == .locked && engine.lockCallCount == 1
                && store.items.isEmpty && store.deletedItems.isEmpty && store.folders.isEmpty
                && model.presentation.primary == nil && model.presentation.handoff == nil
                && model.presentedEditorMode == nil && large.panel == nil && !quickController.isVisible
                && board.changeCount == boardGeneration && trash.enteredCount == 2
        }
        guard store.status == .unlocked, model.navigation.isCurrent(in: store),
              let menu = model.presentation.menuState, menu.marker.window === main, !menu.writing,
              model.presentation.handoff == nil, inventoryMatches(step), clipboardMatches(step) else { return false }
        if step.usesMainWindow {
            guard menu.mainWindowFocused, model.acceptsPresentation(in: store), !quickController.isVisible,
                  !quick.isPresented, large.panel == nil else { return false }
        }
        if step.reached(.handoff) {
            guard model.selectedSection == .allItems, model.presentation.showsDetails,
                  model.selectedItemId == login.id,
                  let access = VaultDetailAccess(store: store, model: model, item: login),
                  access.isCurrent, access.canReadFields, access.primaryVisible == (step == .revealed)
            else { return false }
        } else if model.presentation.primary != nil {
            return false
        }

        let folder = VaultSidebarSection.folder(id: "folder-101")
        let selected = model.selectedItemId
        switch step {
        case .ready, .cancelled:
            return model.selectedSection == .secureNotes && selected == note.id
        case .contextualNote, .folderLogin, .nameFocused, .draftNamed, .duplicate:
            return main.attachedSheet === key && editorMatches(step, in: key)
        case .newFolder, .folderNamed, .renameFolder, .renameSelected, .renameTyped:
            guard main.attachedSheet === key, let form = menu.folderForm, form.marker.window === key,
                  form.scope.isCurrent(in: store, model: model) else { return false }
            switch form.action {
            case .create:
                guard step == .newFolder || step == .folderNamed else { return false }
                return editing(key, text: step == .newFolder ? "" : "x")
            case .rename(let target):
                guard model.selectedSection == folder, target.choice.id == "folder-101",
                      target.isCurrent(in: store, model: model), selected == saved?.id else { return false }
                return editing(key, text: step == .renameTyped ? "y" : "x", selected: step == .renameSelected)
            case .move, .moveSelection:
                return false
            }
        case .folderCreated:
            return model.selectedSection == folder && selected == nil
        case .saved, .renamed, .duplicateCancelled, .trashCancelled:
            return model.selectedSection == folder && selected == saved?.id && menu.pending == nil
        case .trashConfirmation, .confirmedTarget:
            guard main.attachedSheet === key, let prompt = menu.pending, prompt.isCurrent,
                  case .trash(let target) = prompt.action, !target.inTrash, target.id == saved?.id,
                  selected == target.id, target.version == store.itemVersion(for: target.id)
            else { return false }
            if step == .trashConfirmation { promptID = prompt.id }
            return step == .trashConfirmation || (promptID != nil && prompt.id != promptID)
        case .trashed:
            return model.selectedSection == folder && selected == nil && model.filteredItems(in: store).isEmpty
        case .trashOpened, .trashSelected, .trashReopened, .trashReselected:
            guard model.selectedSection == .trash, model.filteredItems(in: store).map(\.id) == ["item-101"] else {
                return false
            }
            if step == .trashOpened || step == .trashReopened { return selected == nil }
            guard selected == saved?.id, !(key.firstResponder is NSText) else { return false }
            return model.navigation.canMove(.back, model: model, in: store) && VaultCopyFocus.allows(key.firstResponder)
        case .backToFolder:
            return model.selectedSection == folder && model.filteredItems(in: store).isEmpty
                && model.navigation.canMove(.forward, model: model, in: store)
        case .restored, .detailsHidden:
            return model.selectedSection == .trash && model.filteredItems(in: store).isEmpty
                && model.presentation.showsDetails == (step == .restored)
        case .quickSearch, .quickResult:
            let query = step == .quickSearch ? "" : "z"
            guard key is QuickAccessPanel, quickController.isVisible, quick.isPresented(in: store),
                  quick.isSearchFocused, quick.inputTarget(.search, in: store) != nil,
                  quick.searchQuery == query, editing(key, text: query), !model.presentation.showsDetails
            else { return false }
            return step == .quickSearch || (quick.searchResults(in: store).map(\.id) == [login.id]
                && quick.selectedItemId == login.id)
        case .handoff, .itemCopied, .revealed, .masked, .dismissed:
            return model.searchQuery.isEmpty && VaultCopyFocus.allows(key.firstResponder)
                && model.largeTypePresentationId == nil && model.presentation.largeTypePanel == nil
        case .passwordPage, .usernamePage, .pageCopied:
            guard let panel = large.panel, panel === key, panel === model.presentation.largeTypePanel,
                  panel.sharingType == .none, panel.contentView != nil, VaultCopyFocus.allows(key.firstResponder),
                  let page = model.largeTypePage(store: store), page.count == 2,
                  let field = model.activeLargeTypeSelection(store: store)?.current else { return false }
            if step == .passwordPage {
                panelID = page.presentationId
                return page.index == 1 && field == .password
            }
            return page.presentationId == panelID && page.index == 0 && field == .username
        case .findFocused, .cleared:
            return model.searchQuery.isEmpty && editing(key, text: "") && model.filteredItems(in: store).count == 3
        case .filtered, .selectAll, .textProtected:
            if step == .filtered, (key.firstResponder as? NSTextView)?.selectedRange().length != 0 { return false }
            return model.searchQuery == "z" && model.filteredItems(in: store).map(\.id) == [login.id]
                && editing(key, text: "z", selected: step != .filtered)
                && selectedTextKeys == (step == .textProtected ? 1 : 0)
        case .locked:
            return false
        }
    }

    private func editorMatches(_ step: CommandStep, in key: NSWindow) -> Bool {
        guard let mode = model.presentedEditorMode, !mode.draft.isEditing,
              mode.draft.state(for: mode.access, in: store) == .current else { return false }
        let draft = mode.draft
        if step == .contextualNote {
            return mode.id == "create-secureNote" && draft.cipherType == .secureNote && draft.name.isEmpty
        }
        guard draft.cipherType == .login, draft.folderId == "folder-101", !draft.isApiCredential else { return false }
        if step == .duplicate {
            return draft.isDuplicate && draft.name == "w" && draft.duplicateSource(in: store) == saved
        }
        let name = step == .draftNamed ? "w" : ""
        return mode.id == "create-login" && !draft.isDuplicate && draft.name == name
            && (step == .folderLogin || editing(key, text: name))
    }

    func editing(_ key: NSWindow, text: String, selected: Bool = false) -> Bool {
        guard let editor = key.firstResponder as? NSTextView, editor.isEditable, editor.isFieldEditor,
              editor.window === key, !(editor.delegate is NSSecureTextField), !editor.hasMarkedText(),
              editor.string == text, editor.selectedRanges.count == 1 else { return false }
        return !selected || editor.selectedRange() == NSRange(location: 0, length: text.utf16.count)
    }

    private func inventoryMatches(_ step: CommandStep) -> Bool {
        guard let active = try? engine.listItems(), let deleted = try? engine.listDeletedItems(),
              let folders = try? engine.listFolders(), active == store.items, deleted == store.deletedItems,
              folders == store.folders, store.publishedItem(for: login.id) == login,
              store.publishedItem(for: note.id) == note else { return false }
        if step.reached(.folderCreated) {
            guard folders.count == 1, let folder = folders.first, folder.id == "folder-101",
                  folder.name == (step.reached(.renamed) ? "y" : "x") else { return false }
        } else if !folders.isEmpty {
            return false
        }
        guard step.reached(.saved) else {
            return active.count == 2 && deleted.isEmpty && engine.createdNewItems.isEmpty && trash.enteredCount == 0
        }
        guard engine.createdNewItems.count == 1, let item = store.publishedItem(for: "item-101"),
              item.name == "w", item.folderId == "folder-101", item.cipherType == .login,
              item.login?.fido2Credentials.isEmpty == true, item.login?.password == nil else { return false }
        if step == .saved, saved == nil { saved = item }
        var original = item
        original.deletedDate = nil
        guard original == saved else { return false }
        if step.reached(.trashed) && !step.reached(.restored) {
            return trash.enteredCount == 1 && active.count == 2 && deleted == [item] && item.deletedDate != nil
        }
        return trash.enteredCount == (step.reached(.restored) ? 2 : 0) && active.count == 3 && deleted.isEmpty
    }

    private func clipboardMatches(_ step: CommandStep) -> Bool {
        guard step.reached(.itemCopied) else {
            return board.changeCount == boardGeneration && store.frecency.isEmpty
        }
        let page = step.reached(.pageCopied)
        let expected = page ? login.login?.username : login.login?.password
        guard let expected, board.string(forType: .string) == expected,
              let types = board.types, types.contains(.concealed), types.contains(.transient),
              types.contains(.autoGenerated), store.frecency.count == 1,
              store.frecency[login.id]?.useCount == (page ? 2 : 1) else { return false }
        if step == .itemCopied || step == .pageCopied {
            return board.changeCount > boardGeneration
        }
        return board.changeCount == boardGeneration
    }
}
