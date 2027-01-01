import AppKit
import RealCoffeeKit
import SwiftUI

enum VaultListSelection: Equatable {
    case single(String?)
    case multiple([VaultStore.ItemVersion])

    var singleID: String? {
        if case .single(let id) = self { return id }
        return nil
    }

    var isMultiple: Bool {
        if case .multiple = self { return true }
        return false
    }

    var ids: Set<String> {
        switch self {
        case .single(let id): return id.map { Set([$0]) } ?? []
        case .multiple(let versions): return Set(versions.map(\.itemId))
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.single(let a), .single(let b)):
            a == b && (a ?? "").utf8.elementsEqual((b ?? "").utf8)
        case (.multiple(let a), .multiple(let b)):
            a == b
        default:
            false
        }
    }
}

enum VaultBatchCommand {
    case favorite(Bool)
    case move(VaultFolderTarget?)
    case trash
    case restore
}

struct VaultBatchTarget: Equatable {
    private struct Row: Equatable {
        let version: VaultStore.ItemVersion
        let favorite: Bool
        let folderID: String?
        let personal: Bool
        let requiresReprompt: Bool
        let inTrash: Bool

        @MainActor
        init?(version: VaultStore.ItemVersion, store: VaultStore) {
            let id = version.itemId
            guard store.itemVersion(for: id) == version, let item = store.publishedItem(for: id),
                  id != ".", id != "..", id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.contains("/"), !id.contains("\\"), id.rangeOfCharacter(from: .controlCharacters) == nil,
                  item.deletedDate == nil || store.confirmedTrashGeneration(for: version) != nil else { return nil }
            self.version = version
            favorite = item.favorite
            folderID = item.folderId
            personal = item.organizationId == nil && item.collectionIds.isEmpty
            requiresReprompt = VaultSplitViewModel.requiresReprompt(item)
            inTrash = item.deletedDate != nil
        }
    }

    let scope: VaultFolderScope
    private let editorGeneration: UInt64
    private let source: VaultFolderTarget?
    private let rows: [Row]

    var count: Int { rows.count }
    var inTrash: Bool { rows.first?.inTrash == true }
    var canMove: Bool { rows.allSatisfy { $0.personal && !$0.inTrash && !$0.requiresReprompt } }

    var trashedVersions: [VaultStore.ItemVersion] {
        guard rows.allSatisfy({ $0.personal && $0.inTrash }) else { return [] }
        return rows.map(\.version)
    }

    @MainActor
    fileprivate init?(menu: VaultMenuContext, versions: [VaultStore.ItemVersion]) {
        scope = menu.folderScope
        editorGeneration = menu.model.editorGeneration
        if let id = menu.model.sourceFolderID {
            guard let choice = menu.store.folderChoice(id: id) else { return nil }
            source = VaultFolderTarget(choice: choice, scope: scope)
        } else {
            source = nil
        }
        rows = versions.compactMap { Row(version: $0, store: menu.store) }
        guard !rows.isEmpty, rows.count == versions.count, Set(versions).count == versions.count,
              isCurrent(in: menu.store, model: menu.model) else { return nil }
    }

    func changes(for command: VaultBatchCommand) -> [VaultStore.ItemVersion] {
        guard rows.allSatisfy(\.personal) else { return [] }
        switch command {
        case .favorite(let favorite):
            guard !inTrash else { return [] }
            return rows.filter { $0.favorite != favorite }.map(\.version)
        case .move(let folder):
            guard canMove else { return [] }
            guard let folder else { return rows.filter { $0.folderID != nil }.map(\.version) }
            let id = folder.choice.id
            return rows.filter { $0.folderID?.utf8.elementsEqual(id.utf8) != true }.map(\.version)
        case .trash:
            return inTrash ? [] : rows.map(\.version)
        case .restore:
            return trashedVersions
        }
    }

    @MainActor
    func isCurrent(
        in store: VaultStore,
        model: VaultSplitViewModel,
        after completed: [VaultStore.ItemVersion: VaultStore.ItemVersion] = [:]
    ) -> Bool {
        guard editorGeneration == model.editorGeneration, scope.isCurrent(in: store, model: model),
              source?.isCurrent(in: store, model: model) != false,
              case .multiple(let selection) = model.listSelection else { return false }
        guard completed.values.allSatisfy({ store.itemVersion(for: $0.itemId) == $0 }) else { return false }
        let pending = selection.filter { completed[$0] == nil }
        guard model.containsRows(pending, in: store) else { return false }
        if count == 1, !model.containsRows(rows.map(\.version), in: store) { return false }
        for row in rows where completed[row.version] == nil {
            guard Row(version: row.version, store: store) == row else { return false }
        }
        return true
    }
}

extension VaultSplitViewModel {
    var sourceFolderID: String? {
        sourceFolderID(for: selectedSection, filter: selectedFolderId)
    }

    private func sourceFolderID(for section: VaultSidebarSection, filter: String?) -> String? {
        switch section {
        case .folder(let id): id
        case .trash: nil
        default: filter
        }
    }

    func containsRows(_ versions: [VaultStore.ItemVersion], in store: VaultStore) -> Bool {
        containsRows(versions, in: store, section: selectedSection, folderID: selectedFolderId, query: searchQuery)
    }

    func containsRows(
        _ versions: [VaultStore.ItemVersion], in store: VaultStore,
        section: VaultSidebarSection, folderID: String?, query: String
    ) -> Bool {
        if section == .watchtower && query.isEmpty { return false }
        let source = sourceFolderID(for: section, filter: folderID)
        if let source, store.folderChoice(id: source) == nil { return false }
        for version in versions {
            let id = version.itemId
            guard store.itemVersion(for: id) == version,
                  let item = store.publishedItem(for: id),
                  matchesSection(item, section: section, store: store, selectedFolderId: folderID) else { return false }
            if let source, item.folderId?.utf8.elementsEqual(source.utf8) != true { return false }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || versions.isEmpty { return true }
        let results = store.search(query: trimmed, includeDeleted: section == .trash)
        let hits = Set(results.compactMap { store.itemVersion(for: $0.item.id) })
        return versions.allSatisfy(hits.contains)
    }
}

extension VaultMenuContext {
    var ownsSelection: Bool {
        guard current, model.acceptsStore(store), model.presentation.windowPhase == .ready else { return false }
        if let owner = model.presentation.menuState { return owner === state }
        return true
    }

    func itemSelection(for items: [FfiVaultItem]) -> Binding<Set<String>> {
        let revision = model.listRevision
        let windowRevision = state.windowRevision
        let viewport = model.navigation.viewport
        let epoch = model.detailRevealEpoch
        let visible = Set(items.compactMap { store.itemVersion(for: $0.id) })
        return Binding(
            get: { ownsSelection && !selectionNeedsRepair ? model.listSelection.ids : [] },
            set: { ids in
                guard ownsSelection, hasFocus(), windowRevision == state.windowRevision,
                      viewport === model.navigation.viewport,
                      revision == model.listRevision, epoch == model.detailRevealEpoch else { return }
                if case .multiple(let selected) = model.listSelection,
                   !model.containsRows(selected, in: store) { return }
                let versions = ids.sorted().compactMap { store.itemVersion(for: $0) }
                guard versions.count == ids.count, versions.allSatisfy(visible.contains),
                      model.containsRows(versions, in: store) else { return }
                model.selectRows(versions, in: store)
            }
        )
    }

    var selectionNeedsRepair: Bool {
        guard current, !state.writing, case .multiple(let versions) = model.listSelection else { return false }
        if let owner = model.presentation.menuState, owner !== state { return false }
        return !model.containsRows(versions, in: store)
    }

    func batchTarget(for clicked: Set<String>? = nil) -> VaultBatchTarget? {
        guard canManageFolders, case .multiple(let selected) = model.listSelection else { return nil }
        if let clicked {
            let versions = clicked.sorted().compactMap { store.itemVersion(for: $0) }
            guard !versions.isEmpty, versions.count == clicked.count else { return nil }
            if versions.count == 1, let row = versions.first, !selected.contains(row) {
                return VaultBatchTarget(menu: self, versions: [row])
            }
            guard versions.count == 1 || versions == selected else { return nil }
        }
        return VaultBatchTarget(menu: self, versions: selected)
    }

    var batchError: String? {
        guard let error = state.batchFailure, store.isCurrentSession(of: error.version) else { return nil }
        return error.message
    }

    @discardableResult
    func perform(
        _ command: VaultBatchCommand, on target: VaultBatchTarget, event: NSEvent? = nil
    ) -> Task<Void, Never>? {
        if let event, event.type == .keyDown {
            let window = state.marker.window
            guard target.count > 1, !event.isARepeat,
                  window == nil || event.windowNumber == 0 || event.windowNumber == window?.windowNumber,
                  VaultCopyFocus.allows(window?.firstResponder) else { return nil }
        }
        if case .trash = command {
            requestSelectionTrash(target)
            return nil
        }
        return submitBatch(command, on: target)
    }

    func canApplyBatch(_ command: VaultBatchCommand, to target: VaultBatchTarget) -> Bool {
        guard canManageFolders, state.folderScope === target.scope, target.isCurrent(in: store, model: model),
              !target.changes(for: command).isEmpty else { return false }
        if case .move(let folder?) = command {
            return folder.scope === target.scope && folder.isCurrent(in: store, model: model)
        }
        return true
    }

    func submitBatch(
        _ command: VaultBatchCommand, on target: VaultBatchTarget, confirmation: VaultMenuPrompt? = nil
    ) -> Task<Void, Never>? {
        guard canApplyBatch(command, to: target) else { return nil }
        if case .trash = command {
            guard let confirmation, case .trashSelection(let confirmed) = confirmation.action, confirmed == target,
                  state.approved == confirmation.id, state.latest == confirmation.id else { return nil }
        }
        state.writing = true
        return Task {
            defer {
                state.writing = false
                if state.folderScope === target.scope { state.folderScope = nil }
            }
            await applyBatch(command, on: target) {
                mainWindowReady && (confirmation == nil || state.latest == confirmation?.id)
            }
        }
    }

    func moveSelection(
        _ target: VaultBatchTarget, to folder: VaultFolderTarget, ready: @MainActor () -> Bool
    ) async {
        guard state.writing else { return }
        await applyBatch(.move(folder), on: target, createdFolder: true, ready: ready)
    }

    private func applyBatch(
        _ command: VaultBatchCommand, on target: VaultBatchTarget, createdFolder: Bool = false,
        ready: @MainActor () -> Bool
    ) async {
        let changes = target.changes(for: command)
        guard let first = changes.first else { return }
        let epoch = model.detailRevealEpoch
        var completed: [VaultStore.ItemVersion: VaultStore.ItemVersion] = [:]
        var attempted = false
        var needsSync = false
        defer { state.batchProgress = nil }
        for version in changes {
            guard !Task.isCancelled, ownsSelection, ready(), !model.isVerifyingReprompt,
                  state.folderScope === target.scope,
                  target.isCurrent(in: store, model: model, after: completed) else { break }
            if case .move(let folder?) = command {
                guard folder.scope === target.scope, folder.isCurrent(in: store, model: model) else { break }
            }
            if !attempted {
                state.batchFailure = nil
                model.errorMessage = nil
            }
            attempted = true
            state.batchProgress = (first, completed.count + 1, changes.count)
            guard let published = try? await write(command, version: version) else {
                needsSync = true
                break
            }
            completed[version] = published
        }
        guard ownsSelection, store.isCurrentSession(of: first) else { return }
        if case .trash = command, !completed.isEmpty { needsSync = true }
        if needsSync, !Task.isCancelled, !store.syncInProgress {
            if case .trash = command {
                needsSync = (try? await store.refreshTrash()) == nil
            } else {
                needsSync = (try? await store.sync()) == nil
            }
        }
        guard ownsSelection, store.isCurrentSession(of: first) else { return }
        if completed.count != changes.count, attempted || createdFolder {
            let prefix = createdFolder ? "Folder created. " : ""
            let noun = changes.count == 1 ? "change" : "changes"
            let outcome = "\(completed.count) of \(changes.count) \(noun) confirmed."
            let next = needsSync ? "Sync the vault before trying again." : "Check the vault before trying again."
            state.batchFailure = (first, "\(prefix)\(outcome) \(next)")
        } else if case .trash = command, needsSync {
            state.batchFailure = (first, "Moved to Trash. Sync the vault before deleting permanently.")
        }
        guard attempted, epoch == model.detailRevealEpoch, case .multiple(let versions) = model.listSelection else {
            return
        }
        let refreshed = versions.map { completed[$0] ?? $0 }
        if model.containsRows(refreshed, in: store) {
            model.selectRows(refreshed, in: store)
        } else {
            model.selectedItemId = nil
        }
    }

    private func write(
        _ command: VaultBatchCommand, version: VaultStore.ItemVersion
    ) async throws -> VaultStore.ItemVersion? {
        let id = version.itemId
        guard store.itemVersion(for: id) == version, var item = store.publishedItem(for: id) else { return nil }
        let verifyDestination: Bool
        switch command {
        case .favorite(let favorite):
            item.favorite = favorite
            verifyDestination = false
        case .move(let folder):
            item.folderId = folder?.choice.id
            verifyDestination = true
        case .trash:
            try await store.softDeleteItem(id: id, awaitingSync: true)
            guard store.isCurrentSession(of: version), let current = store.itemVersion(for: id),
                  store.confirmedTrashGeneration(for: current) != nil else { return nil }
            return current
        case .restore:
            let restored = try await store.restoreItem(id: id)
            guard store.isCurrentSession(of: version), restored.id.utf8.elementsEqual(id.utf8),
                  restored.deletedDate == nil else { return nil }
            return store.itemVersion(matching: restored)
        }
        let result = try await store.updateItemWithVersion(item, verifyDestination: verifyDestination)
        guard store.isCurrentSession(of: version), result.item.favorite == item.favorite,
              result.item.folderId == item.folderId,
              (result.item.folderId ?? "").utf8.elementsEqual((item.folderId ?? "").utf8),
              result.item.deletedDate == nil else { return nil }
        return result.version
    }
}
