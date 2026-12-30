import RealCoffeeKit
import SwiftUI

@MainActor
struct iOSDetailAccess {
    let store: VaultStore
    let splitViewModel: VaultSplitViewModel
    let scope: VaultDetailAccess
    private let showsVaultItem: Bool

    static func itemForDisplay(
        _ id: String, openedAt version: VaultStore.ItemVersion?, store: VaultStore
    ) -> FfiVaultItem? {
        guard let version, version.itemId.utf8.elementsEqual(id.utf8), store.isCurrentSession(of: version) else {
            return nil
        }
        return store.publishedItem(for: id)
    }

    init?(store: VaultStore, splitViewModel: VaultSplitViewModel, item: FfiVaultItem, showsVaultItem: Bool) {
        guard store.itemVersion(matching: item) != nil else { return nil }
        self.init(store: store, splitViewModel: splitViewModel, itemId: item.id, showsVaultItem: showsVaultItem)
    }

    init?(store: VaultStore, splitViewModel: VaultSplitViewModel, itemId: String, showsVaultItem: Bool) {
        guard !showsVaultItem || splitViewModel.openVaultItemId?.utf8.elementsEqual(itemId.utf8) == true,
              let scope = VaultDetailAccess(store: store, model: splitViewModel, id: itemId)
        else { return nil }
        self.store = store
        self.splitViewModel = splitViewModel
        self.scope = scope
        self.showsVaultItem = showsVaultItem
    }

    var isCurrent: Bool {
        let id = scope.target.version.itemId
        return scope.isCurrent
            && (!showsVaultItem || splitViewModel.openVaultItemId?.utf8.elementsEqual(id.utf8) == true)
    }

    var item: FfiVaultItem? {
        guard isCurrent else { return nil }
        return store.publishedItem(for: scope.target.version.itemId)
    }

    var canReadFields: Bool {
        isCurrent && scope.canReadFields
    }

    func notesContent(retaining previous: EnvironmentNote? = nil) -> ItemNotesContent? {
        guard canReadFields else {
            previous?.invalidate()
            return nil
        }
        return ItemNotesContent.make(for: scope, store: store, model: splitViewModel, retaining: previous)
    }

    func largeTypeAction(_ fieldId: String) -> (() -> Void)? {
        guard canReadFields else { return nil }
        return scope.largeTypeAction(fieldId)
    }

    func requestTrash() -> DetailTrashConfirmation? {
        guard let item, item.deletedDate == nil, splitViewModel.pendingTrash == nil,
              let target = splitViewModel.requestTrash(item, from: .detail, store: store)
        else { return nil }
        return DetailTrashConfirmation(splitViewModel: splitViewModel, target: target)
    }
}

extension EnvironmentValues {
    @Entry var detailAccess: iOSDetailAccess? = nil
}
