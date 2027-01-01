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
    case environments
    case sshKeys
    case watchtower
    case folder(id: String)
    case trash

    var id: Self { self }

    func matchesSelection(_ other: Self) -> Bool {
        switch (self, other) {
        case (.folder(let first), .folder(let second)): first.utf8.elementsEqual(second.utf8)
        default: self == other
        }
    }
}

struct ItemEditorMode: Identifiable {
    let id: String
    let draft: ItemEditorViewModel
    let access: VaultDetailAccess?

    @MainActor
    static func create(_ type: FfiCipherType) -> Self {
        Self(id: "create-\(type)", draft: ItemEditorViewModel(creating: type), access: nil)
    }

    @MainActor
    static var createApiCredential: Self {
        Self(id: "create-api-credential", draft: ItemEditorViewModel(creatingApiCredential: nil), access: nil)
    }

    @MainActor
    static func edit(_ item: FfiVaultItem, access: VaultDetailAccess? = nil) -> Self {
        Self(id: "edit-\(item.id)", draft: ItemEditorViewModel(editing: item), access: access)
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
struct VaultDetailAccess {
    private weak var store: VaultStore?
    private weak var model: VaultSplitViewModel?
    let wasProtected: Bool
    private let listRevision: UInt64
    let target: VaultSplitViewModel.DetailTarget

    init?(store: VaultStore, model: VaultSplitViewModel, item: FfiVaultItem) {
        guard store.itemVersion(matching: item) != nil else { return nil }
        self.init(store: store, model: model, id: item.id)
    }

    init?(store: VaultStore, model: VaultSplitViewModel, id: String) {
        guard let target = model.detailTarget(for: id, store: store),
              let item = store.publishedItem(for: id)
        else { return nil }
        self.store = store
        self.model = model
        wasProtected = VaultSplitViewModel.requiresReprompt(item)
        listRevision = model.listRevision
        self.target = target
    }

    var isCurrent: Bool {
        guard let model, let store else { return false }
        return model.isCurrent(target, store: store)
    }

    var canReadFields: Bool {
        guard let model, let store else { return false }
        return model.isRevealed(target, store: store)
    }

    var canToggleInline: Bool {
        guard canReadFields else { return false }
        #if os(macOS)
        guard let model, let store else { return false }
        if let state = model.presentation.menuState {
            return state.mainWindowFocused && model.acceptsPresentation(in: store)
        }
        #endif
        return true
    }

    var canDeletePermanently: Bool {
        guard let store, isCurrent else { return false }
        #if os(macOS)
        return store.canDeleteTrash && store.trashTarget(for: target.version) != nil
        #else
        return store.confirmedTrashGeneration(for: target.version) != nil
        #endif
    }

    func belongs(to model: VaultSplitViewModel) -> Bool {
        self.model === model
    }

    func largeTypeAction(_ fieldId: String) -> (() -> Void)? {
        guard let model, let store else { return nil }
        return model.largeTypeAction(fieldId, target: target, store: store)
    }

    func matches(_ other: VaultDetailAccess) -> Bool {
        store === other.store && model === other.model && target == other.target && listRevision == other.listRevision
    }

    func duplicateSource(in store: VaultStore, for draft: ItemEditorViewModel? = nil) -> FfiVaultItem? {
        guard self.store === store, let model, model.listRevision == listRevision, canReadFields else { return nil }
        if let draft, model.presentedEditorMode?.draft !== draft { return nil }
        return store.publishedItem(for: target.version.itemId)
    }

    func draftState(in store: VaultStore) -> DraftState {
        guard self.store === store, let model, model.detailStore === store,
              store.isCurrentSession(of: target.version)
        else { return .expired }
        guard model.detailRevealEpoch == target.detailRevealEpoch,
              let current = model.detailTarget(for: target.version.itemId, store: store),
              let item = model.selectedItem(in: store)
        else { return .unavailable }
        guard !wasProtected || VaultSplitViewModel.requiresReprompt(item) else { return .unavailable }
        guard model.isRevealed(current, store: store) else { return .requiresVerification }
        return current == target ? .current : .changed
    }

    func canCompleteSave(of id: String, in store: VaultStore) -> Bool {
        guard self.store === store, let model, model.detailStore === store,
              store.isCurrentSession(of: target.version), let selection = model.requestedItemId
        else { return false }
        return model.detailRevealEpoch == target.detailRevealEpoch
            && selection.utf8.elementsEqual(target.version.itemId.utf8)
            && selection.utf8.elementsEqual(id.utf8)
    }

    var draftVerification: (model: VaultSplitViewModel, access: VaultDetailAccess)? {
        guard let store, let model, draftState(in: store) == .requiresVerification,
              let access = VaultDetailAccess(store: store, model: model, id: target.version.itemId)
        else { return nil }
        return (model, access)
    }
}

#if os(macOS)
extension VaultDetailAccess {
    var defaultPresentation: LargeTypePresentation? {
        guard let store, let model, model.presentation.showsDetails, canReadFields,
              let item = model.selectedItem(in: store) else { return nil }
        return LargeTypePresentation(item: item, startingAt: nil, store: store)
    }

    var primaryVisible: Bool {
        guard let model, model.presentation.primary == target else { return false }
        return canReadFields
    }

    func togglePrimary() {
        guard let model, canToggleInline, defaultPresentation?.startsAtPrimary == true else { return }
        model.presentation.primary = primaryVisible ? nil : target
    }

    struct InlineReveal {
        fileprivate let target: VaultSplitViewModel.DetailTarget
        fileprivate let session: UUID
    }

    func secondaryVisible(_ reveal: InlineReveal?) -> Bool {
        guard let reveal, reveal.target == target, reveal.session == model?.inlineRevealSession else { return false }
        return canReadFields
    }

    func toggleSecondary(_ reveal: inout InlineReveal?) {
        guard let model, canToggleInline else { return }
        reveal = secondaryVisible(reveal) ? nil : InlineReveal(target: target, session: model.inlineRevealSession)
    }
}
#endif

@MainActor
@Observable
final class VaultSplitViewModel {
    #if os(macOS)
    let presentation = VaultPresentationState()
    let navigation = VaultNavigation()

    func bindNavigation(to store: VaultStore) {
        bindDetailStore(store)
        navigation.bind(to: store, model: self)
    }

    func retireNavigationActions(_ state: VaultMenuState? = nil) {
        listRevision &+= 1
        trashSequence &+= 1
        cancelTrash()
        endDetailReveal()
        let owner = state ?? presentation.menuState
        owner?.retireNavigationActions()
    }

    func clearNavigation() {
        errorMessage = nil
        navigation.clear()
        retireNavigationActions()
        selectedItemId = nil
        selectedFolderId = nil
        selectedSection = .allItems
        searchQuery = ""
    }

    struct PresentationAuthority: Equatable {
        fileprivate let model: ObjectIdentifier
        fileprivate let detailEpoch: Int
        fileprivate let approval: VaultStore.ItemVersion?
    }

    var presentationAuthority: PresentationAuthority {
        PresentationAuthority(model: ObjectIdentifier(self), detailEpoch: detailRevealEpoch, approval: repromptVerification)
    }

    func acceptsStore(_ store: VaultStore) -> Bool {
        (detailStore == nil || detailStore === store) && store.status == .unlocked
    }

    func acceptsPresentation(in store: VaultStore) -> Bool {
        acceptsStore(store)
            && presentedEditorMode == nil && !isNewFolderSheetPresented && !isGeneratorPresented
            && pendingTrash == nil && !isVerifyingReprompt && presentation.menuState?.blocksPresentation != true
            && largeTypePage(store: store) == nil
    }
    #endif

    private(set) var listRevision: UInt64 = 0
    @ObservationIgnored private(set) var sidebarSelectionGeneration: UInt64 = 0

    private func filterChanged(clearingSelection: Bool = false) {
        listRevision &+= 1
        #if os(macOS)
        navigation.edited(filter: true)
        #endif
        if clearingSelection {
            selectedItemId = nil
            return
        }
        #if os(macOS)
        if listSelection.isMultiple {
            selectedItemId = nil
        } else if let id = selectedItemId, let store = detailStore, let version = store.itemVersion(for: id),
                  !containsRows([version], in: store) {
            let approved = repromptVerification != nil && store.repromptVersion(for: id) == repromptVerification
            retireDetailActions(retainingApproval: approved)
        }
        #endif
    }

    var selectedSection: VaultSidebarSection = .allItems {
        didSet {
            usageSnapshot = nil
            if !oldValue.matchesSelection(selectedSection) {
                sidebarSelectionGeneration &+= 1
                filterChanged(clearingSelection: oldValue == .environments || selectedSection == .environments)
            }
        }
    }
    var selectedFolderId: String? {
        didSet {
            usageSnapshot = nil
            if oldValue != selectedFolderId || !(oldValue ?? "").utf8.elementsEqual((selectedFolderId ?? "").utf8) {
                sidebarSelectionGeneration &+= 1
                filterChanged(clearingSelection: selectedSection == .environments)
            }
        }
    }
    @ObservationIgnored private var usageSnapshot: [String: Int]?
    private var usageSnapshotRevision: Int = 0
    #if os(macOS)
    private var requestedSelection = VaultListSelection.single(nil)
    fileprivate var requestedItemId: String? { requestedSelection.singleID }

    var listSelection: VaultListSelection {
        requestedSelection.isMultiple ? requestedSelection : .single(selectedItemId)
    }

    private func isRowRefresh(_ versions: [VaultStore.ItemVersion], in store: VaultStore) -> Bool {
        guard case .multiple(let previous) = requestedSelection else { return false }
        return previous.elementsEqual(versions) { old, new in
            old.itemId.utf8.elementsEqual(new.itemId.utf8)
                && store.isCurrentSession(of: old)
                && store.itemVersion(for: new.itemId) == new
        }
    }

    func selectRows(_ versions: [VaultStore.ItemVersion], in store: VaultStore) {
        bindDetailStore(store)
        guard versions.count > 1 else {
            selectedItemId = versions.first?.itemId
            return
        }
        let next = VaultListSelection.multiple(versions)
        guard requestedSelection != next else { return }
        if !isRowRefresh(versions, in: store) {
            navigation.edited(filter: false)
        }
        requestedSelection = next
        selectedEnvironment = nil
        trashSequence &+= 1
        cancelTrash()
        endDetailReveal()
    }
    #else
    fileprivate private(set) var requestedItemId: String?
    #endif
    private var selectedEnvironment: VaultStore.EnvironmentMembership?
    var selectedItemId: String? {
        get {
            guard selectedSection == .environments else { return requestedItemId }
            guard let requestedItemId, let detailStore, let selectedEnvironment,
                  detailStore.environmentMembership(for: requestedItemId, folderId: selectedFolderId) == selectedEnvironment
            else { return nil }
            return requestedItemId
        }
        set {
            var membership: VaultStore.EnvironmentMembership?
            if selectedSection == .environments, let newValue {
                membership = detailStore?.environmentMembership(for: newValue, folderId: selectedFolderId)
            }
            #if os(macOS)
            let next = VaultListSelection.single(newValue)
            guard requestedSelection != next || selectedEnvironment != membership else { return }
            navigation.edited(filter: false)
            requestedSelection = next
            #else
            let sameId = requestedItemId == newValue && (requestedItemId ?? "").utf8.elementsEqual((newValue ?? "").utf8)
            guard !sameId || selectedEnvironment != membership else { return }
            requestedItemId = newValue
            #endif
            selectedEnvironment = membership
            endDetailReveal()
        }
    }
    var openVaultItemId: String? {
        didSet {
            if oldValue != openVaultItemId || !(oldValue ?? "").utf8.elementsEqual((openVaultItemId ?? "").utf8) {
                endDetailReveal()
            }
        }
    }
    private(set) var detailRevealEpoch: Int = 0
    private(set) var inlineRevealSession = UUID()
    var searchQuery: String = "" {
        didSet {
            if !oldValue.utf8.elementsEqual(searchQuery.utf8) { filterChanged() }
        }
    }
    var searchFocusRequestToken: Int = 0
    var isNewFolderSheetPresented: Bool = false
    var newFolderName: String = ""
    var isGeneratorPresented: Bool = false
    @ObservationIgnored private(set) var editorGeneration: UInt64 = 0
    var presentedEditorMode: ItemEditorMode? {
        didSet {
            if oldValue?.draft !== presentedEditorMode?.draft {
                editorGeneration &+= 1
                oldValue?.draft.cancel()
                if oldValue?.draft.isDuplicate == true { listRevision &+= 1 }
            }
        }
    }
    #if os(macOS)
    private struct IncompleteDeletion: Error {
        let result: TrashDeletion?
    }

    private var failedDeletion: TrashDeletion?
    private var commandError: String?
    var errorMessage: String? {
        get {
            if let failedDeletion, detailStore?.trashDeletion === failedDeletion {
                return "Deletion was not confirmed. Check Trash before trying again."
            }
            return commandError
        }
        set {
            failedDeletion = nil
            commandError = newValue
        }
    }
    #else
    var errorMessage: String?
    #endif
    private(set) var trashTarget: TrashTarget?
    @ObservationIgnored private var trashSequence: UInt64 = 0
    var repromptPassword: String = ""
    private(set) var repromptErrorMessage: String?
    private(set) var isVerifyingReprompt: Bool = false
    @ObservationIgnored fileprivate weak var detailStore: VaultStore?
    @ObservationIgnored private var detailStoreEpoch: UInt64 = 0
    private var repromptVerification: VaultStore.ItemVersion?
    private var revealedSshKey: RevealedSshKey?
    private var largeType: PresentedLargeType?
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

    #if os(macOS)
    static let showsSidebarCountsKey = "showsSidebarCounts"
    var showsSidebarCounts: Bool {
        didSet {
            if oldValue != showsSidebarCounts {
                userDefaults.set(showsSidebarCounts, forKey: Self.showsSidebarCountsKey)
            }
        }
    }

    static let usesCompactListKey = "usesCompactList"
    var usesCompactList: Bool {
        didSet {
            if oldValue != usesCompactList {
                userDefaults.set(usesCompactList, forKey: Self.usesCompactListKey)
            }
        }
    }

    static let groupsByTypeKey = "groupsByType"
    var groupsByType: Bool {
        didSet {
            if oldValue != groupsByType {
                userDefaults.set(groupsByType, forKey: Self.groupsByTypeKey)
            }
        }
    }

    func sidebarCount(for section: VaultSidebarSection, in store: VaultStore) -> Int? {
        guard showsSidebarCounts else { return nil }
        let total = count(for: section, in: store)
        return total > 0 ? total : nil
    }
    #endif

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
        #if os(macOS)
        showsSidebarCounts = userDefaults.object(forKey: Self.showsSidebarCountsKey) as? Bool ?? true
        usesCompactList = userDefaults.object(forKey: Self.usesCompactListKey) as? Bool ?? false
        groupsByType = userDefaults.object(forKey: Self.groupsByTypeKey) as? Bool ?? false
        #endif
    }

    struct DetailTarget: Hashable {
        let version: VaultStore.ItemVersion
        let detailRevealEpoch: Int
    }

    struct TrashTarget: Equatable {
        let version: VaultStore.ItemVersion
        let detail: DetailTarget?
        let sequence: UInt64
    }

    struct LargeTypePage: Hashable {
        let presentationId: UUID
        fileprivate let generation: UInt64
        let index: Int
        let count: Int
        let isTotp: Bool
    }

    struct LargeTypeContent {
        let title: String
        let field: LargeTypeValue
        let remainingSeconds: UInt64?
    }

    private struct PresentedLargeType {
        let id = UUID()
        let context: DetailTarget
        private let fieldIds: [String]
        private var index: Int
        private var generation: UInt64 = 0
        private(set) var timestampSecs: UInt64?

        init(context: DetailTarget, selection: LargeTypePresentation, timestampSecs: UInt64? = nil) {
            self.context = context
            fieldIds = selection.orderedFields.map(\.id)
            index = selection.selectedIndex
            self.timestampSecs = timestampSecs
        }

        var fieldId: String { fieldIds[index] }

        var page: LargeTypePage {
            LargeTypePage(
                presentationId: id,
                generation: generation,
                index: index,
                count: fieldIds.count,
                isTotp: fieldId == LargeTypeField.totp.id
            )
        }

        mutating func cycle(forward: Bool) {
            let offset = forward ? 1 : fieldIds.count - 1
            index = (index + offset) % fieldIds.count
            generation &+= 1
            timestampSecs = nil
        }
    }

    private struct RevealedSshKey {
        let context: DetailTarget
        let key: String
    }

    static func requiresReprompt(_ item: FfiVaultItem) -> Bool {
        (item.reprompt ?? 0) != 0
    }

    private func bindDetailStore(_ store: VaultStore) {
        #if os(macOS)
        if navigation.isBound, !navigation.isCurrent(in: store) { clearNavigation() }
        #endif
        guard detailStore !== store else { return }
        #if os(macOS)
        if detailStore != nil { errorMessage = nil }
        detailStore?.trashDeletion?.stop()
        #endif
        let initialBinding = detailStoreEpoch == 0
        detailStoreEpoch &+= 1
        presentedEditorMode?.draft.bind(to: store)
        if selectedSection == .environments, let requestedItemId {
            selectedEnvironment = initialBinding
                ? store.environmentMembership(for: requestedItemId, folderId: selectedFolderId)
                : nil
        }
        if detailStore != nil {
            #if os(macOS)
            if listSelection.isMultiple {
                selectedItemId = nil
            } else {
                endDetailReveal()
            }
            #else
            endDetailReveal()
            #endif
            cancelTrash()
        }
        detailStore = store
    }

    func detailTarget(for id: String, store: VaultStore) -> DetailTarget? {
        bindDetailStore(store)
        guard let selectedItemId, selectedItemId.utf8.elementsEqual(id.utf8),
              let version = store.itemVersion(for: id)
        else { return nil }
        return DetailTarget(version: version, detailRevealEpoch: detailRevealEpoch)
    }

    func isCurrent(_ target: DetailTarget, store: VaultStore) -> Bool {
        detailStore === store
            && detailRevealEpoch == target.detailRevealEpoch
            && selectedItemId == target.version.itemId
            && store.itemVersion(for: target.version.itemId) == target.version
    }

    private func hasAccess(to item: FfiVaultItem, store: VaultStore) -> Bool {
        guard Self.requiresReprompt(item) else { return true }
        guard let repromptVerification, item.id == selectedItemId else { return false }
        return store.repromptVersion(for: item.id) == repromptVerification
    }

    func isRevealed(_ target: DetailTarget, store: VaultStore) -> Bool {
        guard isCurrent(target, store: store), let item = selectedItem(in: store) else { return false }
        return hasAccess(to: item, store: store)
    }

    func isRevealed(_ item: FfiVaultItem, store: VaultStore) -> Bool {
        #if os(macOS)
        guard !listSelection.isMultiple else { return false }
        #endif
        return hasPublishedAccess(to: item, store: store)
    }

    func hasPublishedAccess(to item: FfiVaultItem, store: VaultStore) -> Bool {
        bindDetailStore(store)
        guard store.itemVersion(matching: item) != nil else { return false }
        return hasAccess(to: item, store: store)
    }

    func largeTypeFields(of item: FfiVaultItem) -> [LargeTypeField] {
        LargeTypePresentation.fields(of: item)
    }

    func largeTypeField(id: String, of item: FfiVaultItem) -> LargeTypeField? {
        LargeTypePresentation.fields(of: item).first { $0.id == id }
    }

    func largeTypeAction(_ fieldId: String, target: DetailTarget, store: VaultStore) -> (() -> Void)? {
        #if os(macOS)
        guard presentation.showsDetails else { return nil }
        #endif
        guard isRevealed(target, store: store), let item = selectedItem(in: store),
              let field = largeTypeField(id: fieldId, of: item), field.isAvailable(for: item, store: store)
        else { return nil }
        return { [weak self, weak store] in
            guard let self, let store, isRevealed(target, store: store),
                  let item = selectedItem(in: store),
                  let field = largeTypeField(id: fieldId, of: item)
            else { return }
            showInLargeType(field, of: item, store: store)
        }
    }

    func canShowSelectedPasswordInLargeType(store: VaultStore) -> Bool {
        guard store.status == .unlocked,
              let item = selectedItem(in: store)
        else {
            return false
        }
        return largeTypeField(id: "password", of: item) != nil && isRevealed(item, store: store)
    }

    func showSelectedPasswordInLargeType(store: VaultStore) {
        guard canShowSelectedPasswordInLargeType(store: store),
              let item = selectedItem(in: store),
              let field = largeTypeField(id: "password", of: item)
        else {
            return
        }
        showInLargeType(field, of: item, store: store)
    }

    private func selectedLargeTypeEntry(
        in store: VaultStore,
        startingAt field: LargeTypeField? = nil
    ) -> (target: DetailTarget, selection: LargeTypePresentation)? {
        guard let selectedItemId,
              let target = detailTarget(for: selectedItemId, store: store),
              isRevealed(target, store: store),
              let item = selectedItem(in: store),
              let selection = LargeTypePresentation(item: item, startingAt: field?.id, store: store)
        else { return nil }
        if let field, selection.current != field { return nil }
        return (target, selection)
    }

    func canShowSelectedItemInLargeType(store: VaultStore) -> Bool {
        selectedLargeTypeEntry(in: store) != nil
    }

    func showSelectedItemInLargeType(store: VaultStore) {
        guard let entry = selectedLargeTypeEntry(in: store) else { return }
        largeType = PresentedLargeType(context: entry.target, selection: entry.selection)
    }

    func showInLargeType(
        _ field: LargeTypeField,
        of item: FfiVaultItem,
        store: VaultStore,
        timestampSecs: UInt64? = nil
    ) {
        #if os(macOS)
        guard !listSelection.isMultiple else { return }
        #endif
        guard let version = store.itemVersion(matching: item) else { return }
        if selectedItemId != item.id {
            if Self.requiresReprompt(item) {
                selectedItemId = item.id
            }
            return
        }
        guard let entry = selectedLargeTypeEntry(in: store, startingAt: field),
              entry.target.version == version
        else { return }
        largeType = PresentedLargeType(context: entry.target, selection: entry.selection, timestampSecs: timestampSecs)
    }

    var largeTypePresentationId: UUID? {
        largeType?.id
    }

    private func currentLargeType(in store: VaultStore) -> (presentation: PresentedLargeType, item: FfiVaultItem)? {
        guard let largeType,
              isRevealed(largeType.context, store: store),
              let item = selectedItem(in: store)
        else { return nil }
        return (largeType, item)
    }

    func activeLargeTypeSelection(store: VaultStore) -> LargeTypePresentation? {
        guard let (presentation, item) = currentLargeType(in: store) else { return nil }
        return LargeTypePresentation(item: item, startingAt: presentation.fieldId, store: store)
    }

    func largeTypePage(store: VaultStore) -> LargeTypePage? {
        currentLargeType(in: store)?.presentation.page
    }

    @discardableResult
    func cycleLargeType(from page: LargeTypePage, forward: Bool, store: VaultStore) -> Bool {
        guard page.count > 1, largeTypePage(store: store) == page else { return false }
        largeType?.cycle(forward: forward)
        return true
    }

    func largeTypeContent(on page: LargeTypePage, store: VaultStore, timestampSecs: UInt64) -> LargeTypeContent? {
        guard largeType?.page == page else { return nil }
        return resolveLargeType(store: store, timestampSecs: timestampSecs)
    }

    @discardableResult
    func copyLargeType(on page: LargeTypePage, store: VaultStore, timestampSecs: UInt64) -> Bool {
        guard let content = largeTypeContent(on: page, store: store, timestampSecs: timestampSecs),
              let item = selectedItem(in: store)
        else { return false }
        return copySecret(content.field.value, of: item, store: store)
    }

    func presentedLargeType(store: VaultStore, timestampSecs: UInt64? = nil) -> LargeTypeValue? {
        resolveLargeType(store: store, timestampSecs: timestampSecs)?.field
    }

    private func resolveLargeType(store: VaultStore, timestampSecs: UInt64?) -> LargeTypeContent? {
        guard let (presentation, item) = currentLargeType(in: store),
              let field = LargeTypePresentation.orderedField(id: presentation.fieldId, of: item)
        else { return nil }
        let value: String?
        var remainingSeconds: UInt64?
        switch field {
        case .username, .keyID:
            value = item.login?.username
        case .password, .credential:
            value = item.login?.password
        case .totp:
            let time = timestampSecs ?? presentation.timestampSecs
            guard let code = try? store.totpCode(for: item, timestampSecs: time) else { return nil }
            value = code.code
            remainingSeconds = code.remainingSeconds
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
        return LargeTypeContent(
            title: item.name,
            field: LargeTypeValue(label: field.label, value: value),
            remainingSeconds: remainingSeconds
        )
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
        guard let target = revealedSshKey?.context,
              store.itemVersion(matching: item) == target.version
        else { return nil }
        return revealedSshPrivateKey(for: target, store: store)
    }

    func revealedSshPrivateKey(for target: DetailTarget, store: VaultStore) -> String? {
        guard let revealedSshKey, revealedSshKey.context == target,
              isRevealed(target, store: store)
        else { return nil }
        return revealedSshKey.key
    }

    @discardableResult
    func revealSshPrivateKey(of item: FfiVaultItem, store: VaultStore) async -> Bool {
        let session = inlineRevealSession
        guard let (key, context) = await fetchSshPrivateKey(of: item, store: store) else {
            return false
        }
        guard !Task.isCancelled, session == inlineRevealSession, isRevealed(context, store: store) else { return false }
        revealedSshKey = RevealedSshKey(context: context, key: key)
        return true
    }

    func hideSshPrivateKey() {
        revealedSshKey = nil
    }

    func hideSshPrivateKey(for target: DetailTarget) {
        if revealedSshKey?.context == target {
            hideSshPrivateKey()
        }
    }

    @discardableResult
    func copySshPrivateKey(of item: FfiVaultItem, store: VaultStore) async -> Bool {
        guard let (key, context) = await fetchSshPrivateKey(of: item, store: store),
              !Task.isCancelled, isRevealed(context, store: store)
        else { return false }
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
        #if os(macOS)
        guard !listSelection.isMultiple else { return false }
        #endif
        guard item.cipherType == .sshKey, store.itemVersion(matching: item) != nil, let value, !value.isEmpty else {
            return false
        }
        _ = store.copySensitive(value, forItemId: item.id)
        return true
    }

    func sshPrivateKeyForCopy(of item: FfiVaultItem, store: VaultStore) async -> String? {
        guard let (key, context) = await fetchSshPrivateKey(of: item, store: store),
              !Task.isCancelled, isRevealed(context, store: store)
        else { return nil }
        return key
    }

    private func fetchSshPrivateKey(
        of item: FfiVaultItem,
        store: VaultStore
    ) async -> (String, DetailTarget)? {
        #if os(macOS)
        guard presentation.showsDetails else { return nil }
        #endif
        guard item.cipherType == .sshKey,
              let pending = detailTarget(for: item.id, store: store),
              isRevealed(item, store: store)
        else {
            return nil
        }
        let key: String?
        do {
            key = try await store.sshPrivateKey(forItemId: item.id)
        } catch {
            if !Task.isCancelled, isCurrent(pending, store: store) {
                errorMessage = AuthViewModel.describeError(error)
            }
            return nil
        }
        guard !Task.isCancelled, isRevealed(pending, store: store) else {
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
        guard item.deletedDate == nil,
              let access = VaultDetailAccess(store: store, model: self, item: item),
              access.canReadFields
        else { return false }
        presentedEditorMode = .edit(item, access: access)
        return true
    }

    @discardableResult
    func submitRepromptPassword(for item: FfiVaultItem, store: VaultStore) async -> Bool {
        guard let pending = repromptTarget(for: item, store: store) else { return false }
        let password = repromptPassword
        repromptPassword = ""
        guard !password.isEmpty else {
            repromptErrorMessage = "Enter your master password."
            return false
        }
        isVerifyingReprompt = true
        repromptErrorMessage = nil
        defer { isVerifyingReprompt = false }

        do {
            try await store.verifyMasterPassword(password)
        } catch {
            if !Task.isCancelled, isCurrent(pending, store: store) {
                repromptErrorMessage = AuthViewModel.describeError(error)
            }
            return false
        }

        return approve(pending, store: store)
    }

    @discardableResult
    func submitRepromptBiometrics(for item: FfiVaultItem, store: VaultStore) async -> Bool {
        guard let pending = repromptTarget(for: item, store: store) else { return false }
        isVerifyingReprompt = true
        repromptErrorMessage = nil
        defer { isVerifyingReprompt = false }

        do {
            try await store.verifyWithBiometrics(reason: "Show this item")
        } catch BiometricAuthError.cancelled, BiometricAuthError.userFallback {
            return false
        } catch {
            if !Task.isCancelled, isCurrent(pending, store: store) {
                repromptErrorMessage = AuthViewModel.describeError(error)
            }
            return false
        }

        return approve(pending, store: store)
    }

    private func repromptTarget(for item: FfiVaultItem, store: VaultStore) -> DetailTarget? {
        guard !Task.isCancelled, !isVerifyingReprompt, Self.requiresReprompt(item),
              let target = detailTarget(for: item.id, store: store),
              store.itemVersion(matching: item) == target.version
        else { return nil }
        return target
    }

    private func approve(_ pending: DetailTarget, store: VaultStore) -> Bool {
        guard !Task.isCancelled, isCurrent(pending, store: store),
              let approval = store.repromptVersion(for: pending.version.itemId)
        else { return false }
        repromptVerification = approval
        return true
    }

    func endDetailReveal() {
        retireDetailActions(retainingApproval: false)
    }

    func retirePresentation() {
        #if os(macOS)
        presentation.environmentExport?.cancel()
        #endif
        retireInlinePresentation()
    }

    func retireInlinePresentation() {
        #if os(macOS)
        presentation.reset()
        #endif
        inlineRevealSession = UUID()
        revealedSshKey = nil
        largeType = nil
    }

    private func retireDetailActions(retainingApproval: Bool) {
        detailRevealEpoch &+= 1
        presentedEditorMode?.draft.invalidatePendingSave()
        retirePresentation()
        if !retainingApproval { repromptVerification = nil }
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
        if selectedSection == .environments { bindDetailStore(store) }
        _ = usageSnapshotRevision
        let source = selectedSection == .trash ? store.deletedItems : store.items
        #if os(macOS)
        guard source.contains(where: { store.itemVersion(for: $0.id) != nil }) else { return [] }
        #endif
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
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
        matchesSection(item, section: section, store: store, selectedFolderId: selectedFolderId)
    }

    func matchesSection(
        _ item: FfiVaultItem,
        section: VaultSidebarSection,
        store: VaultStore,
        selectedFolderId: String?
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
        case .environments:
            return item.deletedDate == nil && item.cipherType == .secureNote
                && store.environmentMembership(for: item.id, folderId: selectedFolderId) != nil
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
        case .favorites, .logins, .apiCredentials, .cards, .identities, .secureNotes, .environments, .sshKeys:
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
        bindDetailStore(store)
        guard let selectedItemId else {
            return nil
        }
        return store.publishedItem(for: selectedItemId)
    }

    func navigateToWatchtowerItem(id: String, in store: VaultStore) {
        #if os(macOS)
        guard acceptsPresentation(in: store), presentation.handoff == nil,
              !store.syncInProgress, let version = store.itemVersion(for: id) else { return }
        bindNavigation(to: store)
        navigation.open(.allItems, item: version, model: self, in: store)
        #else
        selectItemInAllItems(id: id, in: store)
        #endif
    }

    func openItemFromQuickAccess(id: String, in store: VaultStore) {
        #if os(macOS)
        guard acceptsStore(store), let version = store.itemVersion(for: id),
              let item = store.publishedItem(for: id), item.deletedDate == nil else { return }
        guard presentation.showsDetails || acceptsPresentation(in: store) else { return }
        if navigation.isCurrent(in: store) {
            navigation.open(.allItems, item: version, model: self, in: store)
            return
        }
        if !presentation.showsDetails {
            setDetailsVisible(true)
        } else if selectedSection != .allItems || selectedFolderId != nil || !searchQuery.isEmpty {
            retireNavigationActions()
        }
        #endif
        selectItemInAllItems(id: id, in: store)
    }

    private func selectItemInAllItems(id: String, in store: VaultStore) {
        bindDetailStore(store)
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

    var pendingTrash: PendingTrash? {
        guard let target = trashTarget, let store = detailStore,
              isCurrent(target, store: store),
              let item = store.publishedItem(for: target.version.itemId), item.deletedDate == nil
        else { return nil }
        return PendingTrash(id: item.id, name: item.name, origin: target.detail == nil ? .list : .detail)
    }

    @discardableResult
    func requestTrash(_ item: FfiVaultItem, from origin: TrashRequestOrigin, store: VaultStore) -> TrashTarget? {
        #if os(macOS)
        guard !listSelection.isMultiple else { return nil }
        #endif
        guard item.deletedDate == nil, let version = store.itemVersion(matching: item) else { return nil }
        bindDetailStore(store)
        let detail = origin == .detail ? detailTarget(for: item.id, store: store) : nil
        guard origin == .list || detail != nil else { return nil }
        trashSequence &+= 1
        trashTarget = TrashTarget(version: version, detail: detail, sequence: trashSequence)
        return trashTarget
    }

    func isCurrent(_ target: TrashTarget, store: VaultStore) -> Bool {
        guard trashTarget == target, detailStore === store,
              store.itemVersion(for: target.version.itemId) == target.version
        else { return false }
        guard let detail = target.detail else { return true }
        return isCurrent(detail, store: store)
    }

    func cancelTrash() {
        trashTarget = nil
    }

    func takePendingTrash() -> PendingTrash? {
        defer { cancelTrash() }
        return pendingTrash
    }

    @discardableResult
    func confirmTrash(_ target: TrashTarget, store: VaultStore) -> Task<Void, Never>? {
        guard isCurrent(target, store: store), takePendingTrash() != nil else { return nil }
        return dispatchRemoval(of: target.version, store: store, permanent: false) {
            self.trashSequence == target.sequence
        }
    }

    func dispatchRemoval(
        of version: VaultStore.ItemVersion,
        store: VaultStore,
        permanent: Bool,
        requestIsCurrent: @escaping @MainActor () -> Bool
    ) -> Task<Void, Never>? {
        guard store.itemVersion(for: version.itemId) == version else { return nil }
        if detailStore == nil { bindDetailStore(store) }
        guard detailStore === store else { return nil }
        let origin = detailStoreEpoch
        return Task {
            guard !Task.isCancelled, requestIsCurrent(), origin == detailStoreEpoch, detailStore === store,
                  store.itemVersion(for: version.itemId) == version
            else { return }
            if permanent {
                guard let item = store.publishedItem(for: version.itemId),
                      store.confirmedTrashGeneration(for: item) != nil
                else { return }
                await deletePermanently(id: version.itemId, store: store)
            } else {
                await softDelete(id: version.itemId, store: store)
            }
        }
    }

    func softDelete(id: String, store: VaultStore) async {
        await moveTrashItem(id: id, store: store, restoring: false) {
            #if os(macOS)
            guard let version = store.itemVersion(for: id) else { return }
            try await store.softDeleteItem(id: id, awaitingSync: true)
            guard store.isCurrentSession(of: version), detailStore === store else { return }
            do {
                try await store.refreshTrash()
            } catch {
                if store.isCurrentSession(of: version), detailStore === store {
                    errorMessage = "Moved to Trash. Sync the vault before deleting permanently."
                }
            }
            #else
            try await store.softDeleteItem(id: id)
            #endif
        }
    }

    func restore(id: String, store: VaultStore) async {
        await moveTrashItem(id: id, store: store, restoring: true) {
            _ = try await store.restoreItem(id: id)
        }
    }

    func deletePermanently(id: String, store: VaultStore) async {
        #if os(macOS)
        guard store.canDeleteTrash, let version = store.itemVersion(for: id),
              let target = store.trashTarget(for: version) else { return }
        await moveTrashItem(id: id, store: store, restoring: false) {
            let result = await store.deleteTrashedItems([target])
            guard result?.deleted == 1 else { throw IncompleteDeletion(result: result) }
        }
        #else
        await moveTrashItem(id: id, store: store, restoring: false) {
            try await store.deleteItem(id: id)
        }
        #endif
    }

    private func moveTrashItem(
        id: String,
        store: VaultStore,
        restoring: Bool,
        operation: @MainActor () async throws -> Void
    ) async {
        guard let version = store.itemVersion(for: id) else { return }
        bindDetailStore(store)
        let origin = detailStoreEpoch
        errorMessage = nil
        let previous = selectedItemId
        if restoring {
            selectedItemId = id
        } else if previous == id {
            selectedItemId = nil
        }
        let optimistic = selectedItemId
        let selectionEpoch = detailRevealEpoch
        do {
            try await operation()
        } catch {
            guard origin == detailStoreEpoch, detailStore === store, store.isCurrentSession(of: version)
            else { return }
            if detailRevealEpoch == selectionEpoch {
                if let previous {
                    if store.itemVersion(for: previous) != nil { selectedItemId = previous }
                } else {
                    selectedItemId = nil
                }
            } else if selectedItemId == optimistic {
                return
            }
            #if os(macOS)
            if let incomplete = error as? IncompleteDeletion {
                if let result = incomplete.result, result.failed > 0 || result.unknown > 0 {
                    failedDeletion = result
                }
                return
            }
            #endif
            if errorMessage == nil {
                errorMessage = AuthViewModel.describeError(error)
            }
        }
    }

    func toggleFavorite(_ item: FfiVaultItem, store: VaultStore) async {
        guard store.itemVersion(matching: item) != nil else { return }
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
        guard canEdit(item, store: store) else { return }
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
