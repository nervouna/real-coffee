import Foundation
import Observation
import RealCoffeeKit

enum VaultSidebarSection: Hashable, Sendable, Identifiable {
    case allItems
    case favorites
    case logins
    case apiCredentials
    case cards
    case identities
    case secureNotes
    case sshKeys
    case watchtower
    case folder(id: String)
    case trash

    var id: Self { self }
}

enum ItemEditorMode: Identifiable {
    case create(FfiCipherType)
    case createApiCredential
    case edit(FfiVaultItem)

    var id: String {
        switch self {
        case .create(let cipherType):
            return "create-\(String(describing: cipherType))"
        case .createApiCredential:
            return "create-api-credential"
        case .edit(let item):
            return "edit-\(item.id)"
        }
    }
}

enum TrashRequestOrigin: Equatable {
    case list
    case detail
}

struct PendingTrash: Equatable {
    let id: String
    let name: String
    let origin: TrashRequestOrigin
}

@MainActor
@Observable
final class VaultSplitViewModel {
    var selectedSection: VaultSidebarSection = .allItems {
        didSet { usageSnapshot = nil }
    }
    var selectedFolderId: String? {
        didSet { usageSnapshot = nil }
    }
    @ObservationIgnored private var usageSnapshot: [String: Int]?
    private var usageSnapshotRevision: Int = 0
    var selectedItemId: String? {
        didSet {
            if oldValue != selectedItemId {
                endDetailReveal()
            }
        }
    }
    var openVaultItemId: String?
    private(set) var detailRevealEpoch: Int = 0
    var searchQuery: String = ""
    var searchFocusRequestToken: Int = 0
    var isNewFolderSheetPresented: Bool = false
    var newFolderName: String = ""
    var isGeneratorPresented: Bool = false
    var presentedEditorMode: ItemEditorMode?
    var errorMessage: String?
    private(set) var pendingTrash: PendingTrash?
    var repromptPassword: String = ""
    private(set) var repromptErrorMessage: String?
    private(set) var isVerifyingReprompt: Bool = false
    private var repromptVerification: RepromptVerification?
    private var revealedSshKey: RevealedSshKey?
    private var largeType: PresentedLargeType?
    @ObservationIgnored private weak var largeTypeRepromptStore: VaultStore?
    @ObservationIgnored private weak var observedLargeTypeStore: VaultStore?
    private let userDefaults: UserDefaults
    static let itemListSortKey = "itemListSort"
    var itemListSort: VaultItemSort {
        didSet {
            usageSnapshot = nil
            if oldValue != itemListSort,
               let data = try? JSONEncoder().encode(itemListSort) {
                userDefaults.set(data, forKey: Self.itemListSortKey)
            }
        }
    }

    static let hidesEmptyCategoriesKey = "hidesEmptyCategories"
    var hidesEmptyCategories: Bool {
        didSet {
            if oldValue != hidesEmptyCategories {
                userDefaults.set(hidesEmptyCategories, forKey: Self.hidesEmptyCategoriesKey)
            }
        }
    }

    var sortKeySelection: VaultItemSort.Key {
        get { itemListSort.key }
        set { itemListSort.select(newValue) }
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        itemListSort = userDefaults.data(forKey: Self.itemListSortKey)
            .flatMap { try? JSONDecoder().decode(VaultItemSort.self, from: $0) }
            ?? VaultItemSort()
        hidesEmptyCategories = userDefaults.object(forKey: Self.hidesEmptyCategoriesKey) as? Bool ?? true
    }

    private struct RepromptVerification: Equatable {
        let itemId: String
        let detailRevealEpoch: Int
        let sessionEpoch: UInt64
    }

    private struct PresentedLargeType {
        let context: RepromptVerification
        weak var store: VaultStore?
        let selection: LargeTypePresentation
        let timestampSecs: UInt64?
    }

    private struct RevealedSshKey {
        let context: RepromptVerification
        let item: FfiVaultItem
        let key: String
    }

    static func requiresReprompt(_ item: FfiVaultItem) -> Bool {
        (item.reprompt ?? 0) != 0
    }

    func isRevealed(_ item: FfiVaultItem, store: VaultStore) -> Bool {
        guard Self.requiresReprompt(item) else {
            return true
        }
        guard store.status == .unlocked, item.id == selectedItemId else {
            return false
        }
        return repromptVerification == currentVerification(for: item.id, store: store)
    }

    func largeTypeFields(of item: FfiVaultItem) -> [LargeTypeField] {
        LargeTypePresentation.fields(of: item)
    }

    func largeTypeField(id: String, of item: FfiVaultItem) -> LargeTypeField? {
        LargeTypePresentation.fields(of: item).first { $0.id == id }
    }

    private func authorizedLargeTypeItem(in store: VaultStore) -> FfiVaultItem? {
        guard store.status == .unlocked,
              let item = selectedItem(in: store),
              isRevealed(item, store: store),
              !Self.requiresReprompt(item) || largeTypeRepromptStore === store
        else { return nil }
        return item
    }

    func canShowSelectedPasswordInLargeType(store: VaultStore) -> Bool {
        guard let item = authorizedLargeTypeItem(in: store) else { return false }
        return largeTypeField(id: "password", of: item) != nil
    }

    func showSelectedPasswordInLargeType(store: VaultStore) {
        guard let item = authorizedLargeTypeItem(in: store),
              let field = largeTypeField(id: "password", of: item)
        else { return }
        showInLargeType(field, of: item, store: store)
    }

    func canShowSelectedItemInLargeType(store: VaultStore) -> Bool {
        guard let item = authorizedLargeTypeItem(in: store) else { return false }
        return LargeTypePresentation(item: item, startingAt: nil, store: store) != nil
    }

    func showSelectedItemInLargeType(store: VaultStore) {
        guard let item = authorizedLargeTypeItem(in: store) else { return }
        presentLargeType(item, startingAt: nil, store: store, timestampSecs: nil)
    }

    func showInLargeType(
        _ field: LargeTypeField,
        of item: FfiVaultItem,
        store: VaultStore,
        timestampSecs: UInt64? = nil
    ) {
        if selectedItemId != item.id {
            if store.status == .unlocked, Self.requiresReprompt(item),
               store.items.contains(item) || store.deletedItems.contains(item) {
                selectedItemId = item.id
            }
            return
        }
        guard authorizedLargeTypeItem(in: store) == item else { return }
        presentLargeType(item, startingAt: field, store: store, timestampSecs: timestampSecs)
    }

    private func presentLargeType(
        _ item: FfiVaultItem,
        startingAt field: LargeTypeField?,
        store: VaultStore,
        timestampSecs: UInt64?
    ) {
        guard let selection = LargeTypePresentation(item: item, startingAt: field, store: store) else {
            return
        }
        largeType = PresentedLargeType(
            context: currentVerification(for: item.id, store: store),
            store: store,
            selection: selection,
            timestampSecs: timestampSecs
        )
        guard observedLargeTypeStore !== store else { return }
        observedLargeTypeStore = store
        withObservationTracking {
            _ = store.items
            _ = store.deletedItems
        } onChange: { [weak self, weak store] in
            MainActor.assumeIsolated {
                guard let self, let store, self.observedLargeTypeStore === store else { return }
                self.observedLargeTypeStore = nil
                self.dismissLargeType()
            }
        }
    }

    private func currentLargeType(in store: VaultStore) -> (presentation: PresentedLargeType, item: FfiVaultItem)? {
        guard let largeType, largeType.store === store,
              let item = authorizedLargeTypeItem(in: store),
              largeType.context == currentVerification(for: item.id, store: store)
        else { return nil }
        return (largeType, item)
    }

    func activeLargeTypeSelection(store: VaultStore) -> LargeTypePresentation? {
        currentLargeType(in: store)?.presentation.selection
    }

    func presentedLargeType(store: VaultStore, timestampSecs: UInt64? = nil) -> LargeTypeValue? {
        guard let (presentation, item) = currentLargeType(in: store) else { return nil }
        let field = presentation.selection.current
        let value: String?
        switch field {
        case .username, .keyID:
            value = item.login?.username
        case .password, .credential:
            value = item.login?.password
        case .totp:
            let time = timestampSecs ?? presentation.timestampSecs
            value = try? store.totpCode(for: item, timestampSecs: time)?.code
        case .cardholder:
            value = item.card?.cardholderName
        case .cardNumber:
            value = item.card?.number
        case .expiration:
            value = [item.card?.expMonth, item.card?.expYear]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
        case .securityCode:
            value = item.card?.code
        case .ssn:
            value = item.identity?.ssn
        case .passport:
            value = item.identity?.passportNumber
        case .license:
            value = item.identity?.licenseNumber
        case .hidden(let index, _):
            let fields = ApiCredentialPresentation.detailFields(of: item)
            guard fields.indices.contains(index), fields[index].fieldType == .hidden else { return nil }
            value = fields[index].value
        }
        guard let value, !value.isEmpty else { return nil }
        return LargeTypeValue(label: field.label, value: value)
    }

    func dismissLargeType() {
        largeType = nil
    }

    func revealedItem(_ item: FfiVaultItem, store: VaultStore) -> FfiVaultItem? {
        isRevealed(item, store: store) ? item : nil
    }

    @discardableResult
    func copySecret(_ value: String, of item: FfiVaultItem, store: VaultStore) -> Bool {
        guard isRevealed(item, store: store) else {
            return false
        }
        _ = store.copySensitive(value, forItemId: item.id)
        return true
    }

    func totpCode(for item: FfiVaultItem, store: VaultStore, timestampSecs: UInt64) -> FfiTotpCode? {
        guard isRevealed(item, store: store) else {
            return nil
        }
        return try? store.totpCode(for: item, timestampSecs: timestampSecs)
    }

    @discardableResult
    func copyTotp(of item: FfiVaultItem, store: VaultStore, timestampSecs: UInt64) -> Bool {
        guard isRevealed(item, store: store) else {
            return false
        }
        return (try? store.copyTotp(for: item, timestampSecs: timestampSecs)) != nil
    }

    func revealedSshPrivateKey(of item: FfiVaultItem, store: VaultStore) -> String? {
        guard let revealedSshKey,
              isRevealed(item, store: store),
              revealedSshKey.context == currentVerification(for: item.id, store: store),
              revealedSshKey.item == item,
              selectedItem(in: store) == item
        else {
            return nil
        }
        return revealedSshKey.key
    }

    @discardableResult
    func revealSshPrivateKey(of item: FfiVaultItem, store: VaultStore) async -> Bool {
        guard let (key, context) = await fetchSshPrivateKey(of: item, store: store) else {
            return false
        }
        guard selectedItem(in: store) == item else {
            return false
        }
        revealedSshKey = RevealedSshKey(context: context, item: item, key: key)
        return true
    }

    func hideSshPrivateKey() {
        revealedSshKey = nil
    }

    @discardableResult
    func copySshPrivateKey(of item: FfiVaultItem, store: VaultStore) async -> Bool {
        guard let (key, _) = await fetchSshPrivateKey(of: item, store: store) else {
            return false
        }
        _ = store.copySensitive(key, forItemId: item.id)
        return true
    }

    @discardableResult
    func copySshPublicKey(of item: FfiVaultItem, store: VaultStore) -> Bool {
        copyPublicSshValue(item.sshKey?.publicKey, of: item, store: store)
    }

    @discardableResult
    func copySshFingerprint(of item: FfiVaultItem, store: VaultStore) -> Bool {
        copyPublicSshValue(item.sshKey?.keyFingerprint, of: item, store: store)
    }

    private func copyPublicSshValue(_ value: String?, of item: FfiVaultItem, store: VaultStore) -> Bool {
        guard item.cipherType == .sshKey, store.status == .unlocked, let value, !value.isEmpty else {
            return false
        }
        _ = store.copySensitive(value, forItemId: item.id)
        return true
    }

    func sshPrivateKeyForCopy(of item: FfiVaultItem, store: VaultStore) async -> String? {
        await fetchSshPrivateKey(of: item, store: store)?.0
    }

    private func fetchSshPrivateKey(
        of item: FfiVaultItem,
        store: VaultStore
    ) async -> (String, RepromptVerification)? {
        guard item.cipherType == .sshKey,
              item.id == selectedItemId,
              store.status == .unlocked,
              isRevealed(item, store: store)
        else {
            return nil
        }
        let pending = currentVerification(for: item.id, store: store)
        let key: String?
        do {
            key = try await store.sshPrivateKey(forItemId: item.id)
        } catch {
            if pending == currentVerification(for: item.id, store: store) {
                errorMessage = AuthViewModel.describeError(error)
            }
            return nil
        }
        guard store.status == .unlocked,
              item.id == selectedItemId,
              isRevealed(item, store: store),
              pending == currentVerification(for: item.id, store: store)
        else {
            return nil
        }
        guard let key, !key.isEmpty else {
            errorMessage = "This SSH key item has no private key."
            return nil
        }
        return (key, pending)
    }

    func canEdit(_ item: FfiVaultItem, store: VaultStore) -> Bool {
        item.deletedDate == nil && isRevealed(item, store: store)
    }

    @discardableResult
    func beginEditing(_ item: FfiVaultItem, store: VaultStore) -> Bool {
        guard canEdit(item, store: store) else {
            return false
        }
        presentedEditorMode = .edit(item)
        return true
    }

    @discardableResult
    func submitRepromptPassword(for item: FfiVaultItem, store: VaultStore) async -> Bool {
        guard Self.requiresReprompt(item), item.id == selectedItemId, !isVerifyingReprompt else {
            return false
        }
        let password = repromptPassword
        repromptPassword = ""
        guard !password.isEmpty else {
            repromptErrorMessage = "Enter your master password."
            return false
        }
        let pending = currentVerification(for: item.id, store: store)
        isVerifyingReprompt = true
        repromptErrorMessage = nil
        defer { isVerifyingReprompt = false }

        do {
            try await store.verifyMasterPassword(password)
        } catch {
            if pending == currentVerification(for: item.id, store: store) {
                repromptErrorMessage = AuthViewModel.describeError(error)
            }
            return false
        }

        guard store.status == .unlocked,
              item.id == selectedItemId,
              pending == currentVerification(for: item.id, store: store)
        else {
            return false
        }
        largeTypeRepromptStore = store
        repromptVerification = pending
        return true
    }

    @discardableResult
    func submitRepromptBiometrics(for item: FfiVaultItem, store: VaultStore) async -> Bool {
        guard Self.requiresReprompt(item), item.id == selectedItemId, !isVerifyingReprompt else {
            return false
        }
        let pending = currentVerification(for: item.id, store: store)
        isVerifyingReprompt = true
        repromptErrorMessage = nil
        defer { isVerifyingReprompt = false }

        do {
            try await store.verifyWithBiometrics(reason: "Show this item")
        } catch BiometricAuthError.cancelled, BiometricAuthError.userFallback {
            return false
        } catch {
            if pending == currentVerification(for: item.id, store: store) {
                repromptErrorMessage = AuthViewModel.describeError(error)
            }
            return false
        }

        guard store.status == .unlocked,
              item.id == selectedItemId,
              pending == currentVerification(for: item.id, store: store)
        else {
            return false
        }
        largeTypeRepromptStore = store
        repromptVerification = pending
        return true
    }

    private func currentVerification(for itemId: String, store: VaultStore) -> RepromptVerification {
        RepromptVerification(
            itemId: itemId,
            detailRevealEpoch: detailRevealEpoch,
            sessionEpoch: store.sessionEpoch
        )
    }

    func endDetailReveal() {
        detailRevealEpoch &+= 1
        clearReprompt()
    }

    private func clearReprompt() {
        repromptVerification = nil
        largeTypeRepromptStore = nil
        revealedSshKey = nil
        largeType = nil
        repromptPassword = ""
        repromptErrorMessage = nil
    }

    func requestSearchFocus() {
        searchFocusRequestToken &+= 1
    }

    func refreshUsageSnapshot(in store: VaultStore) {
        usageSnapshot = store.frecency.mapValues { Int($0.useCount) }
        usageSnapshotRevision &+= 1
    }

    private func usageCounts(in store: VaultStore) -> [String: Int] {
        if let usageSnapshot { return usageSnapshot }
        let counts = store.frecency.mapValues { Int($0.useCount) }
        usageSnapshot = counts
        return counts
    }

    func filteredItems(in store: VaultStore) -> [FfiVaultItem] {
        _ = usageSnapshotRevision
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            let source = selectedSection == .trash ? store.deletedItems : store.items
            return itemListSort.sorted(
                source.filter { matchesSection($0, section: selectedSection, store: store) },
                usageCounts: usageCounts(in: store)
            )
        }
        let hits = store.search(
            query: trimmedQuery,
            includeDeleted: selectedSection == .trash
        )
        return hits.map(\.item).filter {
            matchesSection($0, section: selectedSection, store: store)
        }
    }

    func matchesSection(
        _ item: FfiVaultItem,
        section: VaultSidebarSection,
        store: VaultStore
    ) -> Bool {
        if let selectedFolderId, case .folder = section {
            _ = selectedFolderId
        } else if let selectedFolderId, section != .trash, item.folderId != selectedFolderId {
            return false
        }
        switch section {
        case .allItems:
            return item.deletedDate == nil
        case .favorites:
            return item.deletedDate == nil && item.favorite
        case .logins:
            return item.deletedDate == nil && item.cipherType == .login && !item.isApiCredential
        case .apiCredentials:
            return item.deletedDate == nil && item.isApiCredential
        case .cards:
            return item.deletedDate == nil && item.cipherType == .card
        case .identities:
            return item.deletedDate == nil && item.cipherType == .identity
        case .secureNotes:
            return item.deletedDate == nil && item.cipherType == .secureNote
        case .sshKeys:
            return item.deletedDate == nil && item.cipherType == .sshKey
        case .watchtower:
            return item.deletedDate == nil
        case .folder(let folderId):
            return item.deletedDate == nil && item.folderId == folderId
        case .trash:
            return item.deletedDate != nil
        }
    }

    func count(for section: VaultSidebarSection, in store: VaultStore) -> Int {
        switch section {
        case .watchtower:
            return watchtowerIssueCount(in: store)
        case .trash:
            return store.deletedItems.count
        default:
            return store.items.filter { matchesSection($0, section: section, store: store) }.count
        }
    }

    func isSidebarSectionVisible(_ section: VaultSidebarSection, in store: VaultStore) -> Bool {
        guard hidesEmptyCategories, section != selectedSection else {
            return true
        }
        switch section {
        case .favorites, .logins, .apiCredentials, .cards, .identities, .secureNotes, .sshKeys:
            return count(for: section, in: store) > 0
        case .allItems, .watchtower, .folder, .trash:
            return true
        }
    }

    func watchtowerIssueCount(in store: VaultStore) -> Int {
        guard let report = store.watchtowerReport else {
            return 0
        }
        var affectedIds = Set<String>()
        for finding in report.weakPasswords {
            affectedIds.insert(finding.itemId)
        }
        for group in report.reusedPasswordGroups {
            for ref in group.items {
                affectedIds.insert(ref.itemId)
            }
        }
        for missing in report.missingTwoFactor {
            affectedIds.insert(missing.itemId)
        }
        return affectedIds.count
    }

    func selectedItem(in store: VaultStore) -> FfiVaultItem? {
        guard let selectedItemId else {
            return nil
        }
        if let active = store.items.first(where: { $0.id == selectedItemId }) {
            return active
        }
        return store.deletedItems.first(where: { $0.id == selectedItemId })
    }

    func navigateToWatchtowerItem(id: String, in store: VaultStore) {
        selectItemInAllItems(id: id, in: store)
    }

    func openItemFromQuickAccess(id: String, in store: VaultStore) {
        selectItemInAllItems(id: id, in: store)
    }

    private func selectItemInAllItems(id: String, in store: VaultStore) {
        selectedSection = .allItems
        selectedFolderId = nil
        searchQuery = ""
        selectedItemId = id
        store.recordUserActivity()
    }

    func sync(store: VaultStore) async {
        errorMessage = nil
        do {
            _ = try await store.sync()
        } catch VaultStoreError.syncAlreadyInProgress {
            return
        } catch {
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    func createFolder(store: VaultStore) async {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Folder name cannot be empty."
            return
        }
        errorMessage = nil
        do {
            let folder = try await store.createFolder(name: trimmed)
            newFolderName = ""
            isNewFolderSheetPresented = false
            selectedSection = .folder(id: folder.id)
        } catch {
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    func requestTrash(_ item: FfiVaultItem, from origin: TrashRequestOrigin) {
        pendingTrash = PendingTrash(id: item.id, name: item.name, origin: origin)
    }

    func cancelTrash() {
        pendingTrash = nil
    }

    func takePendingTrash() -> PendingTrash? {
        defer { pendingTrash = nil }
        return pendingTrash
    }

    func softDelete(id: String, store: VaultStore) async {
        errorMessage = nil
        let previous = selectedItemId
        if previous == id {
            selectedItemId = nil
        }
        do {
            try await store.softDeleteItem(id: id)
        } catch {
            if previous == id, selectedItemId == nil {
                selectedItemId = previous
            }
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    func restore(id: String, store: VaultStore) async {
        errorMessage = nil
        let previous = selectedItemId
        selectedItemId = id
        do {
            try await store.restoreItem(id: id)
        } catch {
            if selectedItemId == id {
                selectedItemId = previous
            }
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    func deletePermanently(id: String, store: VaultStore) async {
        errorMessage = nil
        let previous = selectedItemId
        if previous == id {
            selectedItemId = nil
        }
        do {
            try await store.deleteItem(id: id)
        } catch {
            if previous == id, selectedItemId == nil {
                selectedItemId = previous
            }
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    func toggleFavorite(_ item: FfiVaultItem, store: VaultStore) async {
        errorMessage = nil
        var updated = item
        updated.favorite.toggle()
        do {
            _ = try await store.updateItem(updated)
        } catch {
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    func deletePasskey(at index: Int, from item: FfiVaultItem, store: VaultStore) async {
        errorMessage = nil
        guard var login = item.login, index >= 0, index < login.fido2Credentials.count else {
            return
        }
        var updated = item
        login.fido2Credentials.remove(at: index)
        updated.login = login
        do {
            _ = try await store.updateItem(updated)
        } catch {
            errorMessage = AuthViewModel.describeError(error)
        }
    }
}
