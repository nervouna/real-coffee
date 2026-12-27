import RealCoffeeKit
import SwiftUI

@MainActor
struct iOSDetailAccess {
    let store: VaultStore
    let splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let showsVaultItem: Bool
    let revealEpoch: Int
    private let sessionEpoch: UInt64

    init(store: VaultStore, splitViewModel: VaultSplitViewModel, item: FfiVaultItem, showsVaultItem: Bool) {
        self.store = store
        self.splitViewModel = splitViewModel
        self.item = item
        self.showsVaultItem = showsVaultItem
        revealEpoch = splitViewModel.detailRevealEpoch
        sessionEpoch = store.sessionEpoch
    }

    var isCurrent: Bool {
        store.status == .unlocked
            && sessionEpoch == store.sessionEpoch
            && revealEpoch == splitViewModel.detailRevealEpoch
            && (!showsVaultItem || splitViewModel.openVaultItemId == item.id)
            && splitViewModel.selectedItem(in: store) == item
    }

    var canReadFields: Bool {
        isCurrent && splitViewModel.isRevealed(item, store: store)
    }

    func largeTypeAction(_ fieldId: String) -> (() -> Void)? {
        guard canReadFields, let field = splitViewModel.largeTypeField(id: fieldId, of: item) else {
            return nil
        }
        return {
            guard canReadFields else { return }
            splitViewModel.showInLargeType(field, of: item, store: store)
        }
    }

    func requestTrash() -> DetailTrashConfirmation? {
        guard isCurrent, item.deletedDate == nil, splitViewModel.pendingTrash == nil else {
            return nil
        }
        splitViewModel.requestTrash(item, from: .detail)
        return DetailTrashConfirmation(splitViewModel: splitViewModel) {
            isCurrent
        }
    }
}

extension EnvironmentValues {
    @Entry var detailAccess: iOSDetailAccess? = nil
}
