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

struct iOSVaultRowAppearance {
    let version: VaultStore.ItemVersion?
    let systemImage: String
    let subtitle: String?
    let offersCopy: Bool

    @MainActor
    init(item: FfiVaultItem, store: VaultStore) {
        guard item.cipherType == .secureNote else {
            version = store.itemVersion(for: item.id)
            systemImage = Self.systemImage(of: item)
            subtitle = Self.subtitle(of: item)
            offersCopy = Self.quickSecret(for: item) != nil
            return
        }
        version = store.itemVersion(matching: item)
        guard version != nil else {
            systemImage = Self.systemImage(of: item)
            subtitle = nil
            offersCopy = false
            return
        }
        let environment = store.environmentMembership(for: item.id) != nil
        systemImage = environment ? iOSVaultCategories.environmentSymbol : Self.systemImage(of: item)
        let text = store.publishedNoteSubtitle(for: item.id)
        subtitle = text
        if item.deletedDate == nil, !environment, !VaultSplitViewModel.requiresReprompt(item),
           let notes = item.notes, !notes.isEmpty {
            offersCopy = text != nil || notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } else {
            offersCopy = false
        }
    }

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
        if item.cipherType == .secureNote {
            guard let notes = item.notes, !notes.isEmpty, analyzeDotenv(source: notes).kind == .ordinary else {
                return nil
            }
            return ("Notes", notes)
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
        cancelTrash()
        openVaultItemId = nil
        selectedItemId = nil
        presentedEditorMode = nil
    }

    func selectVaultSection(_ section: VaultSidebarSection, store: VaultStore) {
        guard section != selectedSection, isSidebarSectionVisible(section, in: store) else { return }
        if section == .environments || selectedSection == .environments {
            if openVaultItemId == nil {
                endDetailReveal()
            } else {
                closeVaultItem(store: store)
            }
        }
        selectedSection = section
    }

    func selectVaultFolder(_ folderId: String?, store: VaultStore) {
        selectedFolderId = folderId
        closeExpiredVaultItem(store: store)
    }

    func selectSavedVaultItem(_ item: FfiVaultItem, compact: Bool, store: VaultStore) {
        guard store.itemVersion(matching: item) != nil else { return }
        if selectedSection == .environments {
            guard store.environmentMembership(for: item.id, folderId: selectedFolderId) != nil else { return }
        }
        if compact || selectedSection == .environments { selectedItemId = item.id }
        if !compact { openVaultItemId = item.id }
    }

    var visibleVaultItemId: String? {
        guard let openVaultItemId else { return nil }
        if selectedSection == .environments, selectedItemId?.utf8.elementsEqual(openVaultItemId.utf8) != true {
            return nil
        }
        return openVaultItemId
    }

    func closeExpiredVaultItem(store: VaultStore) {
        if openVaultItemId != nil, visibleVaultItemId == nil {
            closeVaultItem(store: store)
        }
    }

    var compactVaultPath: [String] {
        visibleVaultItemId.map { [$0] } ?? []
    }

    func setCompactVaultPath(_ path: [String], store: VaultStore) {
        if let id = path.last {
            if selectedSection == .environments {
                guard store.environmentMembership(for: id, folderId: selectedFolderId) != nil else { return }
                selectedItemId = id
            }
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
        if selectedSection == .environments {
            selectedItemId = nil
            return
        }
        leaveItemDetail(id: id, store: store)
    }

    func keepVaultItemDetailSelected(id: String, isVisible: Bool, store: VaultStore) {
        guard openVaultItemId?.utf8.elementsEqual(id.utf8) == true else {
            return
        }
        if selectedSection == .environments {
            closeExpiredVaultItem(store: store)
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
    static let environmentSymbol = "chevron.left.forwardslash.chevron.right"

    static let chips: [iOSCategoryChip] = [
        iOSCategoryChip(section: .allItems, title: "All", systemImage: "tray.full"),
        iOSCategoryChip(section: .favorites, title: "Favorites", systemImage: "star"),
        iOSCategoryChip(section: .logins, title: "Logins", systemImage: "person.badge.key"),
        iOSCategoryChip(section: .apiCredentials, title: "API Credentials", systemImage: "key.horizontal"),
        iOSCategoryChip(section: .secureNotes, title: "Notes", systemImage: "note.text"),
        iOSCategoryChip(section: .environments, title: "Environments", systemImage: environmentSymbol),
        iOSCategoryChip(section: .cards, title: "Cards", systemImage: "creditcard"),
        iOSCategoryChip(section: .identities, title: "Identities", systemImage: "person.text.rectangle"),
        iOSCategoryChip(section: .sshKeys, title: "SSH Keys", systemImage: "terminal.fill"),
        iOSCategoryChip(section: .trash, title: "Trash", systemImage: "trash"),
    ]
}
