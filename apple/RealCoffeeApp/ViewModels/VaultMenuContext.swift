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

    @MainActor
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
    let version: VaultStore.ItemVersion
    let modelID: ObjectIdentifier
    let section: VaultSidebarSection
    let detailEpoch: Int
    let inTrash: Bool
    let canDeletePermanently: Bool
    let favorite: Bool
    let folderID: String?
    let authorized: Bool
    let hasWebsite: Bool
    let hasPassword: Bool
    let copyFields: [VaultCopyField]

    var id: String { version.itemId }

    @MainActor
    func isCurrent(in store: VaultStore, model: VaultSplitViewModel) -> Bool {
        guard modelID == ObjectIdentifier(model), detailEpoch == model.detailRevealEpoch,
              section == model.selectedSection, store.itemVersion(for: id) == version
        else { return false }
        return !canDeletePermanently || store.confirmedTrashGeneration(for: version) != nil
    }

    func permits(_ action: VaultItemCommand) -> Bool {
        switch action {
        case .edit: !inTrash && authorized
        case .favorite, .trash: !inTrash
        case .move(let id): !inTrash && authorized && folderID != id
        case .website: authorized && hasWebsite
        case .largeType: authorized && hasPassword
        case .restore: inTrash
        case .delete: canDeletePermanently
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
    let action: Action
    let session: UInt64
    weak var store: VaultStore?
    weak var model: VaultSplitViewModel?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
    }

    @MainActor
    var isCurrent: Bool {
        guard let store, let model, store.status == .unlocked, store.sessionEpoch == session else { return false }
        switch action {
        case .signOut:
            return true
        case .trash(let target), .delete(let target):
            return target.isCurrent(in: store, model: model)
        }
    }
}

@MainActor
struct VaultFieldCopy {
    let field: VaultCopyField
    let perform: @MainActor () -> Void
}

@MainActor
@Observable
final class VaultMenuState {
    struct CopyNotice {
        let id = UUID()
        let field: VaultCopyField
    }

    var copyNotice: CopyNotice?
    let marker = NSView(frame: .zero)
    fileprivate var staged: VaultMenuPrompt?
    fileprivate var latest: UUID?
    fileprivate var approved: UUID?
    fileprivate var writing = false
    fileprivate var commandWindowFocused = false

    var pending: VaultMenuPrompt? {
        guard let staged, staged.isCurrent else { return nil }
        return staged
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
    }

    private var current: Bool {
        store.status == .unlocked && store.sessionEpoch == session
    }

    @discardableResult
    func refreshCommandFocus() -> Bool {
        let focused = hasFocus()
        guard state.commandWindowFocused != focused else { return false }
        state.commandWindowFocused = focused
        return focused
    }

    var focusedCommands: Self? {
        state.commandWindowFocused && mainWindowReady ? self : nil
    }

    private var mainWindowReady: Bool {
        _ = state.commandWindowFocused
        return current && state.pending == nil && model.presentedEditorMode == nil && !model.isNewFolderSheetPresented
            && !model.isGeneratorPresented && model.pendingTrash == nil && hasFocus()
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
        var initialFolder: String?
        if case .folder(let id) = model.selectedSection {
            guard store.folders.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { return }
            initialFolder = id
        }
        let mode = (kind ?? VaultItemKind(section: model.selectedSection)).mode
        mode.draft.bind(to: store)
        mode.draft.setInitialFolder(initialFolder)
        model.presentedEditorMode = mode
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
        if case .folder(let id) = section, !store.folders.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) {
            return
        }
        model.selectedItemId = nil
        model.selectedFolderId = nil
        model.searchQuery = ""
        model.selectedSection = section
    }

    private func visibleItem(for version: VaultStore.ItemVersion) -> FfiVaultItem? {
        let id = version.itemId
        guard current, store.itemVersion(for: id) == version, let item = store.publishedItem(for: id),
              model.matchesSection(item, section: model.selectedSection, store: store) else { return nil }
        if model.searchQuery.isEmpty {
            return model.selectedSection == .watchtower ? nil : item
        }
        guard model.filteredItems(in: store).contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { return nil }
        return item
    }

    func rowTarget(for ids: Set<String>) -> VaultMenuTarget? {
        guard ids.count == 1 else { return nil }
        return target(id: ids.first)
    }

    func target(id: String?) -> VaultMenuTarget? {
        guard let id, let version = store.itemVersion(for: id), let item = visibleItem(for: version) else { return nil }
        return makeTarget(item, version: version)
    }

    private func makeTarget(_ item: FfiVaultItem, version: VaultStore.ItemVersion) -> VaultMenuTarget {
        let authorized = model.isRevealed(item, store: store)
        return VaultMenuTarget(
            version: version,
            modelID: ObjectIdentifier(model),
            section: model.selectedSection,
            detailEpoch: model.detailRevealEpoch,
            inTrash: item.deletedDate != nil,
            canDeletePermanently: store.confirmedTrashGeneration(for: version) != nil,
            favorite: item.favorite,
            folderID: item.folderId,
            authorized: authorized,
            hasWebsite: authorized && VaultMenuTarget.website(for: item) != nil,
            hasPassword: authorized && model.largeTypeField(id: "password", of: item) != nil,
            copyFields: authorized || item.cipherType == .sshKey ? VaultCopyField.fields(for: item) : []
        )
    }

    private func resolve(_ target: VaultMenuTarget) -> FfiVaultItem? {
        guard target.isCurrent(in: store, model: model), let item = visibleItem(for: target.version),
              makeTarget(item, version: target.version) == target else { return nil }
        return item
    }

    func canUse(_ target: VaultMenuTarget?) -> Bool {
        guard isAvailable, let target else { return false }
        return resolve(target) != nil
    }

    private func copyItem(_ field: VaultCopyField, on target: VaultMenuTarget, clickedRow: Bool) -> FfiVaultItem? {
        guard isAvailable, target.copyFields.contains(field),
              clickedRow || model.selectedItemId?.utf8.elementsEqual(target.id.utf8) == true,
              model.largeTypePage(store: store) == nil,
              VaultCopyFocus.allows(state.marker.window?.firstResponder)
        else { return nil }
        return resolve(target)
    }

    func canCopy(_ field: VaultCopyField, on target: VaultMenuTarget, clickedRow: Bool = false) -> Bool {
        copyItem(field, on: target, clickedRow: clickedRow) != nil
    }

    @discardableResult
    func copy(
        _ field: VaultCopyField,
        on target: VaultMenuTarget,
        clickedRow: Bool = false,
        timestampSecs: UInt64? = nil
    ) -> Bool {
        guard let item = copyItem(field, on: target, clickedRow: clickedRow) else { return false }
        switch field {
        case .publicKey:
            guard model.copySshPublicKey(of: item, store: store) else { return false }
        case .fingerprint:
            guard model.copySshFingerprint(of: item, store: store) else { return false }
        default:
            guard target.authorized, let value = field.value(in: item, store: store, timestampSecs: timestampSecs),
                  model.copySecret(value, of: item, store: store) else { return false }
        }
        state.copyNotice = VaultMenuState.CopyNotice(field: field)
        return true
    }

    func fieldCopy(_ field: VaultCopyField, access: VaultDetailAccess) -> VaultFieldCopy? {
        guard access.belongs(to: model), access.isCurrent,
              let target = target(id: access.target.version.itemId),
              target.version == access.target.version, target.copyFields.contains(field)
        else { return nil }
        return VaultFieldCopy(field: field) {
            guard access.isCurrent else { return }
            copy(field, on: target)
        }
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
            model.selectedItemId = item.id
            guard store.itemVersion(for: item.id) == target.version,
                  model.beginEditing(item, store: store) else { return nil }
            model.presentedEditorMode?.draft.bind(to: store)
        case .website:
            if let url = VaultMenuTarget.website(for: item) {
                open?(url)
            }
        case .largeType:
            model.selectedItemId = item.id
            guard let access = VaultDetailAccess(store: store, model: model, id: item.id),
                  access.target.version == target.version else { return nil }
            access.largeTypeAction("password")?()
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
        let prompt = VaultMenuPrompt(action: action, session: session, store: store, model: model)
        state.latest = prompt.id
        state.approved = nil
        state.staged = prompt
    }

    func title(for prompt: VaultMenuPrompt) -> String? {
        guard current, prompt.store === store, prompt.model === model, state.pending == prompt else { return nil }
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
        if state.staged == prompt {
            state.staged = nil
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
                guard !Task.isCancelled, state.latest == prompt.id, isAvailable else { return }
                do {
                    try await store.signOut()
                } catch {
                    if current {
                        model.errorMessage = AuthViewModel.describeError(error)
                    }
                }
            }
        case .trash(let target), .delete(let target):
            return model.dispatchRemoval(of: target.version, store: store, permanent: target.inTrash) {
                state.latest == prompt.id && isAvailable && resolve(target) != nil
            }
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
            case .restore:
                await model.restore(id: item.id, store: store)
                return
            case .favorite:
                item.favorite.toggle()
            case .move(let id):
                if let id, !store.folders.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) { return }
                item.folderId = id
            case .website, .largeType, .edit, .trash, .delete:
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
