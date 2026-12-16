import Foundation
import RealCoffeeKit

struct iOSItemDetailLayout {
    let typeTitle: String
    let apiCredentialRows: [ApiCredentialRow]
    let customFields: [FfiVaultField]
    let showsLoginSections: Bool

    init(item: FfiVaultItem, today: Date = .now) {
        typeTitle = ApiCredentialPresentation.typeTitle(of: item)
        apiCredentialRows = ApiCredentialPresentation.rows(for: item, today: today)
        customFields = ApiCredentialPresentation.detailFields(of: item)
        showsLoginSections = item.cipherType == .login && ApiCredentialPresentation.showsLoginOnlyParts(of: item)
    }
}

enum iOSVaultRowAppearance {
    static func systemImage(of item: FfiVaultItem) -> String {
        ApiCredentialPresentation.systemImage(of: item)
    }

    static func typeLabel(of item: FfiVaultItem) -> String {
        ApiCredentialPresentation.typeTitle(of: item)
    }

    @MainActor
    static func subtitle(of item: FfiVaultItem) -> String? {
        if VaultSplitViewModel.requiresReprompt(item), item.cipherType != .login {
            return nil
        }
        return VaultItemSubtitle.text(for: item)
    }

    @MainActor
    static func quickSecret(for item: FfiVaultItem) -> (label: String, value: String)? {
        guard !VaultSplitViewModel.requiresReprompt(item) else {
            return nil
        }
        if let password = item.login?.password, !password.isEmpty {
            return ("Password", password)
        }
        if let number = item.card?.number, !number.isEmpty {
            return ("Card Number", number)
        }
        if let notes = item.notes, !notes.isEmpty {
            return ("Notes", notes)
        }
        return nil
    }
}

extension VaultSplitViewModel {
    func openItemDetail(id: String) {
        if selectedItemId != id {
            selectedItemId = id
        }
    }

    func closeItemDetail(id: String) {
        if selectedItemId == id {
            selectedItemId = nil
        }
    }

    func leaveItemDetail(id: String, store: VaultStore) {
        guard selectedItemId != id || presentedLargeType(store: store) == nil else {
            return
        }
        closeItemDetail(id: id)
    }

    func hideItemDetail(id: String, store: VaultStore) {
        guard selectedItemId == id, presentedLargeType(store: store) == nil else {
            return
        }
        endDetailReveal()
    }

    func closeLockedVault() {
        selectedItemId = nil
        presentedEditorMode = nil
    }

    func keepItemDetailSelected(id: String, isVisible: Bool, store: VaultStore) {
        guard isVisible,
              selectedItemId == nil,
              store.status == .unlocked,
              store.items.contains(where: { $0.id == id }) || store.deletedItems.contains(where: { $0.id == id })
        else {
            return
        }
        selectedItemId = id
    }
}

struct iOSCategoryChip: Identifiable {
    let section: VaultSidebarSection
    let title: String
    let systemImage: String

    var id: VaultSidebarSection { section }
}

enum iOSVaultCategories {
    static let chips: [iOSCategoryChip] = [
        iOSCategoryChip(section: .allItems, title: "All", systemImage: "tray.full"),
        iOSCategoryChip(section: .favorites, title: "Favorites", systemImage: "star"),
        iOSCategoryChip(section: .logins, title: "Logins", systemImage: "person.badge.key"),
        iOSCategoryChip(section: .apiCredentials, title: "API Credentials", systemImage: "key.horizontal"),
        iOSCategoryChip(section: .secureNotes, title: "Notes", systemImage: "note.text"),
        iOSCategoryChip(section: .cards, title: "Cards", systemImage: "creditcard"),
        iOSCategoryChip(section: .identities, title: "Identities", systemImage: "person.text.rectangle"),
        iOSCategoryChip(section: .sshKeys, title: "SSH Keys", systemImage: "terminal.fill"),
        iOSCategoryChip(section: .trash, title: "Trash", systemImage: "trash"),
    ]
}
