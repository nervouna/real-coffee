import AppKit
import Observation
import RealCoffeeKit
import SwiftUI

struct VaultFolderChoice: Identifiable, Equatable {
    let folder: FfiVaultFolder
    let title: String
    var id: String { folder.id }

    func matches(_ other: FfiVaultFolder) -> Bool {
        folder == other && id.utf8.elementsEqual(other.id.utf8) && folder.name.utf8.elementsEqual(other.name.utf8)
    }
}

extension VaultStore {
    var folderChoices: [VaultFolderChoice] {
        let byID = Dictionary(grouping: folders, by: \.id)
        let valid = folders.filter { folder in
            let id = folder.id
            return !id.isEmpty && id != "." && id != ".." && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
                && !id.contains("/") && !id.contains("\\") && id.rangeOfCharacter(from: .controlCharacters) == nil
                && byID[id]?.count == 1
        }
        let byName = Dictionary(grouping: valid, by: \.name)
        var titles: [String: String] = [:]
        for group in byName.values where group.count > 1 {
            var suffix = 1
            for folder in group.sorted(by: { $0.id < $1.id }) {
                while byName["\(folder.name) (\(suffix))"] != nil { suffix += 1 }
                titles[folder.id] = "\(folder.name) (\(suffix))"
                suffix += 1
            }
        }
        return valid.map { folder in
            VaultFolderChoice(folder: folder, title: titles[folder.id] ?? folder.name)
        }
    }

    func folderChoice(id: String) -> VaultFolderChoice? {
        folderChoices.first { $0.id.utf8.elementsEqual(id.utf8) }
    }
}

@MainActor
final class VaultFolderScope: Equatable {
    private let source: VaultWindowTarget
    private let listRevision: UInt64
    private weak var owner: VaultMenuState?
    private var interrupted = false

    init(_ menu: VaultMenuContext) {
        source = VaultWindowTarget(store: menu.store, model: menu.model, version: nil)
        listRevision = menu.model.listRevision
        owner = menu.state
        withObservationTracking {
            _ = menu.store.syncInProgress
        } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.interrupted = true }
        }
    }

    nonisolated static func == (lhs: VaultFolderScope, rhs: VaultFolderScope) -> Bool {
        lhs === rhs
    }

    func isCurrent(in store: VaultStore, model: VaultSplitViewModel) -> Bool {
        guard let owner, owner.folderScope === self, store.canChangeFolders, !store.syncInProgress, !interrupted,
              model.acceptsStore(store), model.presentation.windowPhase == .ready, model.listRevision == listRevision,
              source.isCurrent(in: store, model: model) else { return false }
        if let active = model.presentation.menuState { return active === owner }
        return true
    }
}

struct VaultFolderTarget: Equatable {
    let choice: VaultFolderChoice
    let scope: VaultFolderScope

    @MainActor
    func isCurrent(in store: VaultStore, model: VaultSplitViewModel) -> Bool {
        guard scope.isCurrent(in: store, model: model),
              let current = store.folderChoice(id: choice.id) else { return false }
        return current.matches(choice.folder) && current.title == choice.title
    }
}

@MainActor
final class VaultFolderForm: Identifiable {
    enum Action {
        case create
        case rename(VaultFolderTarget)
        case move(VaultMenuTarget)
        case moveSelection(VaultBatchTarget)
    }

    let id = UUID()
    let marker = NSView(frame: .zero)
    let scope: VaultFolderScope
    let action: Action

    init(scope: VaultFolderScope, action: Action) {
        self.scope = scope
        self.action = action
    }

    var initialName: String {
        if case .rename(let target) = action { return target.choice.folder.name }
        return ""
    }

    var command: String {
        switch action {
        case .create: "Create"
        case .rename: "Rename"
        case .move: "Create and Move"
        case .moveSelection(let target):
            target.count == 1 ? "Create and Move 1 Item" : "Create and Move \(target.count) Items"
        }
    }

    var title: String {
        if case .rename(let target) = action { return "Rename Folder \"\(target.choice.title)\"" }
        return "New Folder"
    }

    func validName(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.utf8.elementsEqual(initialName.utf8) else { return nil }
        return name
    }
}

extension VaultMenuContext {
    var canManageFolders: Bool {
        guard isAvailable, store.canChangeFolders, !store.syncInProgress,
              model.acceptsPresentation(in: store) else { return false }
        if let owner = model.presentation.menuState { return owner === state }
        return true
    }

    var folderScope: VaultFolderScope {
        if let scope = state.folderScope, scope.isCurrent(in: store, model: model) { return scope }
        let scope = VaultFolderScope(self)
        state.folderScope = scope
        return scope
    }

    var folderDestinations: [VaultFolderTarget] {
        guard canManageFolders else { return [] }
        let scope = folderScope
        return store.folderChoices.map { VaultFolderTarget(choice: $0, scope: scope) }
    }

    var selectedFolder: VaultFolderTarget? {
        folderTarget(for: [model.selectedSection])
    }

    func folderTarget(for sections: Set<VaultSidebarSection>) -> VaultFolderTarget? {
        guard sections.count == 1, let section = sections.first, case .folder(let id) = section, canManageFolders,
              let choice = store.folderChoice(id: id) else { return nil }
        return VaultFolderTarget(choice: choice, scope: folderScope)
    }

    func create(in target: VaultFolderTarget) {
        guard canManageFolders, target.isCurrent(in: store, model: model) else { return }
        let section = VaultSidebarSection.folder(id: target.choice.id)
        if model.selectedSection != section { go(to: section) }
        guard model.selectedSection == section else { return }
        create()
    }

    func renameFocusedFolder(sidebarFocused: Bool, modifiers: EventModifiers) -> Bool {
        guard sidebarFocused, modifiers.isEmpty, !(state.marker.window?.firstResponder is NSButton),
              VaultCopyFocus.allows(state.marker.window?.firstResponder), let target = selectedFolder else { return false }
        renameFolder(target)
        return true
    }

    func renameFolder(_ target: VaultFolderTarget) {
        guard canManageFolders, target.isCurrent(in: store, model: model) else { return }
        presentFolderForm(.rename(target))
    }

    func newFolder(moving item: VaultMenuTarget? = nil) {
        guard canManageFolders else { return }
        if let item {
            guard item.canMove, resolve(item) != nil else { return }
            presentFolderForm(.move(item))
        } else {
            presentFolderForm(.create)
        }
    }

    func newFolder(moving selection: VaultBatchTarget) {
        guard canManageFolders, selection.canMove, selection.scope === state.folderScope,
              selection.isCurrent(in: store, model: model) else { return }
        presentFolderForm(.moveSelection(selection))
    }

    private func presentFolderForm(_ action: VaultFolderForm.Action) {
        state.folderForm = VaultFolderForm(scope: folderScope, action: action)
        model.isNewFolderSheetPresented = true
    }

    var folderForm: VaultFolderForm? {
        guard current, model.isNewFolderSheetPresented, let form = state.folderForm,
              form.scope.isCurrent(in: store, model: model) else { return nil }
        switch form.action {
        case .create: return form
        case .rename(let target): return target.isCurrent(in: store, model: model) ? form : nil
        case .move(let item): return resolve(item) != nil ? form : nil
        case .moveSelection(let selection):
            return state.writing || selection.isCurrent(in: store, model: model) ? form : nil
        }
    }

    func cancel(_ form: VaultFolderForm) {
        guard state.folderForm === form else { return }
        state.folderForm = nil
        if let owner = model.presentation.menuState, owner !== state { return }
        model.isNewFolderSheetPresented = false
    }

    private func accepts(_ form: VaultFolderForm) -> Bool {
        guard folderForm === form, !model.isVerifyingReprompt, model.presentedEditorMode == nil,
              !model.isGeneratorPresented, model.pendingTrash == nil else { return false }
        guard let window = state.marker.window else { return hasFocus() }
        guard let sheet = form.marker.window else { return false }
        return window.attachedSheet === sheet && NSApp.isActive && sheet.isKeyWindow && NSApp.keyWindow === sheet
            && sheet.attachedSheet == nil && NSApp.modalWindow == nil
    }

    @discardableResult
    func submit(_ form: VaultFolderForm, name input: String) -> Task<Void, Never>? {
        guard !state.writing, accepts(form), let name = form.validName(input) else { return nil }
        state.writing = true
        return Task {
            defer {
                state.writing = false
                if state.folderScope === form.scope { state.folderScope = nil }
                cancel(form)
            }
            guard !Task.isCancelled, accepts(form) else { return }
            if case .moveSelection(let selection) = form.action,
               !selection.isCurrent(in: store, model: model) { return }
            model.errorMessage = nil
            do {
                if case .rename(let target) = form.action {
                    let renamed = try await store.renameFolder(target.choice.folder, name: name)
                    guard current, form.scope.isCurrent(in: store, model: model) else { return }
                    guard renamed.id.utf8.elementsEqual(target.choice.id.utf8), renamed.name.utf8.elementsEqual(name.utf8),
                          store.folderChoice(id: renamed.id)?.matches(renamed) == true else {
                        model.errorMessage = "Rename could not be confirmed. Sync the vault before trying again."
                        return
                    }
                    return
                }
                let existing = Set(store.folders.map(\.id))
                let folder = try await store.createFolder(name: name)
                guard current, model.acceptsStore(store) else { return }
                guard !existing.contains(folder.id), folder.name.utf8.elementsEqual(name.utf8),
                      store.folderChoice(id: folder.id)?.matches(folder) == true else {
                    model.errorMessage = "Folder creation could not be confirmed. Sync the vault before trying again."
                    return
                }
                if case .move(let target) = form.action {
                    guard !Task.isCancelled, accepts(form) else {
                        model.errorMessage = "Folder created. The item was not moved."
                        return
                    }
                    await moveItem(target, to: folder.id, createdFolder: true)
                } else if case .moveSelection(let selection) = form.action {
                    guard let choice = store.folderChoice(id: folder.id) else { return }
                    let destination = VaultFolderTarget(choice: choice, scope: form.scope)
                    await moveSelection(selection, to: destination) { accepts(form) }
                } else {
                    guard !Task.isCancelled, accepts(form) else { return }
                    model.selectedItemId = nil
                    model.selectedFolderId = nil
                    model.searchQuery = ""
                    model.selectedSection = .folder(id: folder.id)
                }
            } catch {
                guard current, state.folderForm === form else { return }
                model.errorMessage = "Folder change could not be confirmed. Sync the vault before trying again."
            }
        }
    }

    @discardableResult
    func move(_ target: VaultMenuTarget, to folder: VaultFolderTarget?) -> Task<Void, Never>? {
        let id = folder?.choice.id
        guard canManageFolders, target.permits(.move(id)), resolve(target) != nil,
              folder?.isCurrent(in: store, model: model) != false else { return nil }
        let scope = folderScope
        state.writing = true
        return Task {
            defer { state.writing = false }
            guard mainWindowReady, !Task.isCancelled, !model.isVerifyingReprompt,
                  scope.isCurrent(in: store, model: model), folder?.isCurrent(in: store, model: model) != false else { return }
            await moveItem(target, to: id, createdFolder: false)
        }
    }

    private func moveItem(_ target: VaultMenuTarget, to id: String?, createdFolder: Bool) async {
        guard target.permits(.move(id)), var item = resolve(target) else { return }
        model.errorMessage = nil
        item.folderId = id
        let result = try? await store.updateItemWithVersion(item, verifyDestination: true)
        guard current else { return }
        guard let result, result.version != nil, result.item.folderId == id else {
            model.errorMessage = createdFolder
                ? "Folder created. Move could not be confirmed. Sync the vault before trying again."
                : "Move could not be confirmed. Sync the vault before trying again."
            return
        }
        reconcileFolderSelection()
    }

    private var selectedItemStillVisible: Bool {
        guard let selected = model.selectedItemId else { return true }
        guard let item = store.publishedItem(for: selected), item.deletedDate == nil else { return false }
        guard case .folder(let id) = model.selectedSection else { return true }
        return item.folderId?.utf8.elementsEqual(id.utf8) == true
    }

    var folderSelectionNeedsRepair: Bool {
        guard current, model.acceptsStore(store) else { return false }
        if let owner = model.presentation.menuState, owner !== state { return false }
        if let filter = model.selectedFolderId, store.folderChoice(id: filter) == nil { return true }
        guard case .folder(let id) = model.selectedSection else { return false }
        return store.folderChoice(id: id) == nil || !selectedItemStillVisible
    }

    func reconcileFolderSelection() {
        guard folderSelectionNeedsRepair else { return }
        if let filter = model.selectedFolderId, store.folderChoice(id: filter) == nil { model.selectedFolderId = nil }
        guard case .folder(let id) = model.selectedSection else { return }
        if store.folderChoice(id: id) == nil {
            model.selectedSection = .allItems
            model.selectedFolderId = nil
        }
        if !selectedItemStillVisible { model.selectedItemId = nil }
    }
}
