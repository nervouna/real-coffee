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
