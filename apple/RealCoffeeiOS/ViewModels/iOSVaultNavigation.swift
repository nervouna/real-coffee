import RealCoffeeKit
import SwiftUI

enum iOSTab: Hashable {
    case vault
    case generator
    case watchtower
    case settings

    @MainActor
    func leave(vault: VaultSplitViewModel, watchtower: VaultSplitViewModel) {
        switch self {
        case .vault: vault.endDetailReveal()
        case .watchtower: watchtower.endDetailReveal()
        case .generator, .settings: break
        }
    }
}

@MainActor
struct iOSVaultNavigation {
    private let store: VaultStore
    private let model: VaultSplitViewModel
    private let origin: iOSVaultSelection
    private let sidebar: UInt64
    private let targets: Set<VaultStore.ItemVersion>

    init(store: VaultStore, model: VaultSplitViewModel, displayed: [FfiVaultItem]) {
        self.store = store
        self.model = model
        origin = iOSVaultSelection(store: store, model: model)
        sidebar = model.sidebarSelectionGeneration
        targets = Set(displayed.compactMap { store.itemVersion(for: $0.id) })
    }

    var selection: Binding<String?> {
        Binding(get: { model.visibleVaultItemId }, set: { select($0) })
    }

    var compactPath: Binding<[String]> {
        Binding(get: { model.compactVaultPath }, set: { select($0.last) })
    }

    private var isCurrent: Bool {
        model.sidebarSelectionGeneration == sidebar && origin.isCurrent(store: store, model: model)
    }

    func currentItem(for version: VaultStore.ItemVersion) -> FfiVaultItem? {
        guard isCurrent, targets.contains(version), store.itemVersion(for: version.itemId) == version else { return nil }
        if !model.searchQuery.isEmpty {
            let visible = model.filteredItems(in: store).contains { $0.id.utf8.elementsEqual(version.itemId.utf8) }
            guard visible else { return nil }
        }
        return store.publishedItem(for: version.itemId)
    }

    private func select(_ id: String?) {
        guard isCurrent else { return }
        if let id {
            guard let version = store.itemVersion(for: id), currentItem(for: version) != nil else { return }
            model.setCompactVaultPath([id], store: store)
        } else {
            model.closeVaultItem(store: store)
        }
    }
}
