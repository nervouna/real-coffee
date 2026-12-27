import AppKit
import Observation
import RealCoffeeKit

enum VaultItemKind: String, CaseIterable {
    case login = "Login"
    case apiCredential = "API Credential"
    case card = "Card"
    case identity = "Identity"
    case secureNote = "Secure Note"
    case sshKey = "SSH Key"

    init(section: VaultSidebarSection) {
        switch section {
        case .apiCredentials: self = .apiCredential
        case .cards: self = .card
        case .identities: self = .identity
        case .secureNotes: self = .secureNote
        case .sshKeys: self = .sshKey
        case .logins, .allItems, .favorites, .watchtower, .folder, .trash: self = .login
        }
    }

    var mode: ItemEditorMode {
        switch self {
        case .login: .create(.login)
        case .apiCredential: .createApiCredential
        case .card: .create(.card)
        case .identity: .create(.identity)
        case .secureNote: .create(.secureNote)
        case .sshKey: .create(.sshKey)
        }
    }

    var symbol: String {
        switch self {
        case .login: "person.badge.key"
        case .apiCredential: "key.horizontal"
        case .card: "creditcard"
        case .identity: "person.text.rectangle"
        case .secureNote: "note.text"
        case .sshKey: "terminal.fill"
        }
    }
}

enum VaultItemCommand: Equatable {
    case edit, favorite, website, largeType, trash, restore, delete
    case move(String?)
}

struct VaultMenuTarget: Equatable {
    let storeID: ObjectIdentifier
    let snapshot: UUID
    let id: String
    let session: UInt64
    let section: VaultSidebarSection
    let detailEpoch: Int
    let revision: String?
    let deletedDate: String?
    let favorite: Bool
    let folderID: String?
    let authorized: Bool
    let hasWebsite: Bool
    let hasPassword: Bool

    func permits(_ action: VaultItemCommand) -> Bool {
        switch action {
        case .edit: deletedDate == nil && authorized
        case .favorite, .trash: deletedDate == nil
        case .move(let id): deletedDate == nil && authorized && folderID != id
        case .website: authorized && hasWebsite
        case .largeType: authorized && hasPassword
        case .restore, .delete: deletedDate != nil
        }
    }

    static func website(for item: FfiVaultItem) -> URL? {
        guard item.cipherType == .login, let login = item.login else { return nil }
        for entry in login.uris {
            guard let raw = entry.uri, let url = URL(string: raw, encodingInvalidCharacters: false),
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
            else { continue }
            return url
        }
        return nil
    }
}

struct VaultMenuPrompt: Equatable {
    enum Action: Equatable {
        case signOut
        case trash(VaultMenuTarget)
        case delete(VaultMenuTarget)
    }

    let id = UUID()
    let storeID: ObjectIdentifier
    let action: Action
    let session: UInt64
}

@MainActor
@Observable
final class VaultMenuState {
    let marker = NSView(frame: .zero)
    fileprivate(set) var pending: VaultMenuPrompt?
    fileprivate var approved: UUID?
    fileprivate var writing = false
    @ObservationIgnored private weak var observedStore: VaultStore?
    private(set) var snapshot = UUID()

    fileprivate func observe(_ store: VaultStore, model: VaultSplitViewModel) {
        guard observedStore !== store else { return }
        observedStore = store
        let session = store.sessionEpoch
        withObservationTracking {
            _ = store.items
            _ = store.deletedItems
        } onChange: { [weak self, weak store, weak model] in
            MainActor.assumeIsolated {
                guard let self, let store, self.observedStore === store else { return }
                self.observedStore = nil
                self.snapshot = UUID()
                if let pending = self.pending, pending.action != .signOut {
                    self.pending = nil
                    self.approved = nil
                }
                guard let model, store.sessionEpoch == session else { return }
                if let item = model.selectedItem(in: store), VaultSplitViewModel.requiresReprompt(item),
                   model.isVerifyingReprompt || model.isRevealed(item, store: store) {
                    model.endDetailReveal()
                } else {
                    model.dismissLargeType()
                }
            }
        }
    }

    var mainWindowFocused: Bool {
        guard let window = marker.window else { return false }
        return NSApp.isActive && NSApp.keyWindow === window && window.isKeyWindow
            && window.attachedSheet == nil && NSApp.modalWindow == nil
    }
}

@MainActor
struct VaultMenuContext {
    let store: VaultStore
    let model: VaultSplitViewModel
    let state: VaultMenuState
    private let session: UInt64
    private let hasFocus: @MainActor () -> Bool

    init(
        store: VaultStore,
        model: VaultSplitViewModel,
        state: VaultMenuState,
        hasFocus: @escaping @MainActor () -> Bool
    ) {
        self.store = store
        self.model = model
        self.state = state
        self.session = store.sessionEpoch
        self.hasFocus = hasFocus
        state.observe(store, model: model)
    }

    private var current: Bool {
        store.status == .unlocked && store.sessionEpoch == session
    }

    private var mainWindowReady: Bool {
        current && hasFocus() && model.presentedEditorMode == nil && !model.isNewFolderSheetPresented
            && !model.isGeneratorPresented && model.pendingTrash == nil && state.pending == nil
    }

    var canLock: Bool { mainWindowReady }

    var isAvailable: Bool {
        mainWindowReady && !state.writing && !model.isVerifyingReprompt
    }

    var editingText: Bool {
        (state.marker.window?.firstResponder as? NSTextView)?.isEditable == true
    }

    func sync() async {
        guard isAvailable, !store.syncInProgress else { return }
        await model.sync(store: store)
    }

    func lock() async {
        guard canLock else { return }
        try? await store.lock()
    }

    func openGenerator() {
        guard isAvailable else { return }
        model.isGeneratorPresented = true
    }

    func clearClipboard() {
        guard isAvailable else { return }
        store.clipboardService.clearNow()
    }

    func sort(by key: VaultItemSort.Key) {
        guard isAvailable else { return }
        model.sortKeySelection = key
    }

    func sort(ascending: Bool) {
        guard isAvailable else { return }
        model.itemListSort.ascending = ascending
    }

    func hideEmpty(_ value: Bool) {
        guard isAvailable else { return }
        model.hidesEmptyCategories = value
    }

    func create(_ kind: VaultItemKind? = nil) {
        guard isAvailable else { return }
        model.presentedEditorMode = (kind ?? VaultItemKind(section: model.selectedSection)).mode
    }

    func newFolder() {
        guard isAvailable else { return }
        model.newFolderName = ""
        model.isNewFolderSheetPresented = true
    }

    func find() {
        guard isAvailable else { return }
        model.requestSearchFocus()
    }

    func go(to section: VaultSidebarSection) {
        guard isAvailable, model.isSidebarSectionVisible(section, in: store) else { return }
        if case .folder(let id) = section, !store.folders.contains(where: { $0.id == id }) {
            return
        }
        model.selectedItemId = nil
        model.selectedFolderId = nil
        model.searchQuery = ""
        model.selectedSection = section
    }

    private func visibleItem(id: String) -> FfiVaultItem? {
        guard current, model.selectedSection != .watchtower || !model.searchQuery.isEmpty else { return nil }
        if !model.searchQuery.isEmpty {
            return model.filteredItems(in: store).first { $0.id == id }
        }
        let items = model.selectedSection == .trash ? store.deletedItems : store.items
        guard let item = items.first(where: { $0.id == id }),
              model.matchesSection(item, section: model.selectedSection, store: store)
        else { return nil }
        return item
    }

    func target(id: String?) -> VaultMenuTarget? {
        guard let id, let item = visibleItem(id: id) else { return nil }
        state.observe(store, model: model)
        return makeTarget(item)
    }

    private func makeTarget(_ item: FfiVaultItem) -> VaultMenuTarget {
        let authorized = model.isRevealed(item, store: store)
        return VaultMenuTarget(
            storeID: ObjectIdentifier(store),
            snapshot: state.snapshot,
            id: item.id,
            session: session,
            section: model.selectedSection,
            detailEpoch: model.detailRevealEpoch,
            revision: item.revisionDate,
            deletedDate: item.deletedDate,
            favorite: item.favorite,
            folderID: item.folderId,
            authorized: authorized,
            hasWebsite: authorized && VaultMenuTarget.website(for: item) != nil,
            hasPassword: authorized && model.largeTypeField(id: "password", of: item) != nil
        )
    }

    private func resolve(_ target: VaultMenuTarget) -> FfiVaultItem? {
        guard target.snapshot == state.snapshot, let item = visibleItem(id: target.id),
              makeTarget(item) == target else { return nil }
        return item
    }

    @discardableResult
    func perform(
        _ action: VaultItemCommand,
        on target: VaultMenuTarget,
        open: (@MainActor (URL) -> Void)? = nil
    ) -> Task<Void, Never>? {
        guard isAvailable, target.permits(action), let item = resolve(target) else { return nil }
        switch action {
        case .edit:
            model.beginEditing(item, store: store)
        case .website:
            if let url = VaultMenuTarget.website(for: item) {
                open?(url)
            }
        case .largeType:
            if let field = model.largeTypeField(id: "password", of: item) {
                model.selectedItemId = item.id
                model.showInLargeType(field, of: item, store: store)
            }
        case .trash:
            request(.trash(target))
        case .delete:
            request(.delete(target))
        case .favorite, .move, .restore:
            return mutate(action, target: target)
        }
        return nil
    }

    func requestSignOut() {
        guard isAvailable else { return }
        request(.signOut)
    }

    private func request(_ action: VaultMenuPrompt.Action) {
        state.pending = VaultMenuPrompt(storeID: ObjectIdentifier(store), action: action, session: session)
    }

    func title(for prompt: VaultMenuPrompt) -> String? {
        guard current, prompt.storeID == ObjectIdentifier(store), prompt.session == session,
              state.pending == prompt else { return nil }
        switch prompt.action {
        case .signOut:
            return "Sign out of this account?"
        case .trash(let target):
            return resolve(target).map { "Move \"\($0.name)\" to Trash?" }
        case .delete(let target):
            return resolve(target).map { "Permanently delete \"\($0.name)\"?" }
        }
    }

    func cancel(_ prompt: VaultMenuPrompt) {
        if state.pending == prompt {
            state.pending = nil
            state.approved = nil
        }
    }

    @discardableResult
    func confirm(_ prompt: VaultMenuPrompt) -> Task<Void, Never>? {
        guard state.pending == prompt, state.approved == nil else { return nil }
        state.approved = prompt.id
        return resumeConfirmation()
    }

    @discardableResult
    func resumeConfirmation() -> Task<Void, Never>? {
        guard let prompt = state.pending, state.approved == prompt.id else { return nil }
        guard title(for: prompt) != nil, !state.writing else {
            cancel(prompt)
            return nil
        }
        guard hasFocus() else { return nil }
        cancel(prompt)
        guard isAvailable else { return nil }
        switch prompt.action {
        case .signOut:
            return Task {
                guard isAvailable else { return }
                do {
                    try await store.signOut()
                } catch {
                    if current {
                        model.errorMessage = AuthViewModel.describeError(error)
                    }
                }
            }
        case .trash(let target):
            return mutate(.trash, target: target)
        case .delete(let target):
            return mutate(.delete, target: target)
        }
    }

    private func mutate(_ action: VaultItemCommand, target: VaultMenuTarget) -> Task<Void, Never>? {
        guard target.permits(action), resolve(target) != nil else { return nil }
        state.writing = true
        return Task {
            defer { state.writing = false }
            guard mainWindowReady, !model.isVerifyingReprompt, !Task.isCancelled,
                  var item = resolve(target) else { return }
            switch action {
            case .trash:
                await model.softDelete(id: item.id, store: store)
                return
            case .restore:
                await model.restore(id: item.id, store: store)
                return
            case .delete:
                await model.deletePermanently(id: item.id, store: store)
                return
            case .favorite:
                item.favorite.toggle()
            case .move(let id):
                if let id, !store.folders.contains(where: { $0.id == id }) { return }
                item.folderId = id
            case .website, .largeType, .edit:
                return
            }
            do {
                _ = try await store.updateItem(item)
            } catch {
                if current {
                    model.errorMessage = AuthViewModel.describeError(error)
                }
            }
        }
    }
}
