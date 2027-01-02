import AppKit
import RealCoffeeKit

struct VaultTrashRequest: Equatable {
    enum Scope: Equatable {
        case all(VaultFolderScope)
        case selection(VaultBatchTarget)
        case item(VaultMenuTarget, VaultFolderScope)
    }

    let scope: Scope
    let items: [TrashDeletion.Target]

    @MainActor
    init?(_ scope: Scope, menu: VaultMenuContext) {
        guard menu.canManageFolders, menu.store.canDeleteTrash else { return nil }
        let versions: [VaultStore.ItemVersion]
        switch scope {
        case .all:
            let rows = menu.store.deletedItems
            versions = rows.compactMap { menu.store.itemVersion(for: $0.id) }
            guard versions.count == rows.count else { return nil }
        case .selection(let batch):
            versions = batch.trashedVersions
        case .item(let target, _):
            guard menu.resolve(target) != nil, target.permits(.delete) else { return nil }
            versions = [target.version]
        }
        guard !versions.isEmpty, Set(versions.map(\.itemId)).count == versions.count else { return nil }
        self.scope = scope
        items = versions.compactMap { menu.store.trashTarget(for: $0) }
        guard items.count == versions.count, isCurrent(in: menu.store, model: menu.model) else { return nil }
    }

    @MainActor
    func isCurrent(in store: VaultStore, model: VaultSplitViewModel) -> Bool {
        guard store.canDeleteTrash, items.allSatisfy({ store.hasCurrentTrashTarget($0) }) else { return false }
        switch scope {
        case .all(let source):
            return source.isCurrent(in: store, model: model) && store.containsEntireTrash(items)
        case .selection(let batch):
            return batch.isCurrent(in: store, model: model)
        case .item(let target, let source):
            return source.isCurrent(in: store, model: model) && target.isCurrent(in: store, model: model)
                && model.containsRows([target.version], in: store)
        }
    }

    var emptyingTrash: Bool {
        if case .all = scope { return true }
        return false
    }

    @MainActor
    func title(in store: VaultStore) -> String? {
        if items.count == 1 {
            guard let item = items.first, let name = store.publishedItem(for: item.version.itemId)?.name else { return nil }
            return "Permanently delete \"\(name)\"?"
        }
        if emptyingTrash { return "Permanently delete all \(items.count) items in Trash?" }
        return "Permanently delete \(items.count) selected items?"
    }

    var message: String {
        let scope: String
        if emptyingTrash {
            if items.count == 1 {
                scope = "This deletes 1 item from Trash, even if hidden by search."
            } else {
                scope = "All \(items.count) items in Trash will be deleted, including items hidden by search."
            }
        } else {
            scope = items.count == 1 ? "1 item will be deleted." : "Only the \(items.count) selected items will be deleted."
        }
        return scope + " This cannot be undone."
    }
}

extension VaultMenuContext {
    var emptyTrashTarget: VaultTrashRequest? {
        guard canManageFolders, !store.deletedItems.isEmpty else { return nil }
        return VaultTrashRequest(.all(folderScope), menu: self)
    }

    func permanentDeletionTarget(_ batch: VaultBatchTarget) -> VaultTrashRequest? {
        VaultTrashRequest(.selection(batch), menu: self)
    }

    func deleteConfirmedTrash(_ request: VaultTrashRequest, prompt: VaultMenuPrompt) -> Task<Void, Never>? {
        guard state.approved == prompt.id, state.latest == prompt.id, case .delete(let target) = prompt.action,
              target == request, canManageFolders, request.isCurrent(in: store, model: model) else { return nil }
        return Task {
            guard !Task.isCancelled, state.latest == prompt.id, canManageFolders,
                  request.isCurrent(in: store, model: model) else { return }
            if case .item(let row, _) = request.scope {
                guard resolve(row) != nil else { return }
                await model.deletePermanently(id: row.id, store: store)
                return
            }
            let selection = model.listSelection
            let epoch = model.detailRevealEpoch
            let result = await store.deleteTrashedItems(request.items)
            guard result != nil, ownsSelection, epoch == model.detailRevealEpoch, model.listSelection == selection else {
                return
            }
            if selectionNeedsRepair || selection.ids.contains(where: { store.itemVersion(for: $0) == nil }) {
                model.selectedItemId = nil
            }
        }
    }
}
