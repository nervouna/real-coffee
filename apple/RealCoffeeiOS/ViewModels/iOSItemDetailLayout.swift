import Foundation
import RealCoffeeKit

struct iOSItemDetailLayout {
    let typeTitle: String
    let apiCredentialRows: [ApiCredentialRow]
    let customFields: [FfiVaultField]
    let showsLoginSections: Bool
    let dateLines: [String]

    init(item: FfiVaultItem, today: Date = .now) {
        dateLines = Self.footnote(for: item)
        typeTitle = ApiCredentialPresentation.typeTitle(of: item)
        apiCredentialRows = ApiCredentialPresentation.rows(for: item, today: today)
        customFields = ApiCredentialPresentation.detailFields(of: item)
        showsLoginSections = item.cipherType == .login && ApiCredentialPresentation.showsLoginOnlyParts(of: item)
    }

    private static func footnote(for item: FfiVaultItem) -> [String] {
        let updated = item.revisionDate.map { vaultDateDisplayText($0) }
        let created = item.creationDate.map { vaultDateDisplayText($0) }
        var lines: [String] = []
        if let created, created == updated {
            lines.append("Created and updated \(created)")
        } else {
            if let updated {
                lines.append("Updated \(updated)")
            }
            if let created {
                lines.append("Created \(created)")
            }
        }
        if let deleted = item.deletedDate {
            lines.append("Deleted \(deleted)")
        }
        return lines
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
            if item.cipherType == .secureNote, analyzeDotenv(source: notes).kind != .ordinary {
                return nil
            }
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
        cancelTrash()
        openVaultItemId = nil
        selectedItemId = nil
        presentedEditorMode = nil
    }

    var compactVaultPath: [String] {
        openVaultItemId.map { [$0] } ?? []
    }

    func setCompactVaultPath(_ path: [String], store: VaultStore) {
        if let id = path.last {
            openVaultItemId = id
        } else {
            closeVaultItem(store: store)
        }
    }

    func closeVaultItem(store: VaultStore) {
        guard let id = openVaultItemId else {
            return
        }
        openVaultItemId = nil
        leaveItemDetail(id: id, store: store)
    }

    func keepVaultItemDetailSelected(id: String, isVisible: Bool, store: VaultStore) {
        guard openVaultItemId == id else {
            return
        }
        if isVisible, store.status == .unlocked, selectedItemId != nil {
            openItemDetail(id: id)
        } else {
            keepItemDetailSelected(id: id, isVisible: isVisible, store: store)
        }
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
