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
        case .secureNotes, .environments: self = .secureNote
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

enum VaultPresentationAction: Hashable, Sendable {
    case reveal, largeType

    var keys: String { self == .reveal ? "⌘P" : "⇧⌘P" }
    var command: VaultItemCommand { self == .reveal ? .reveal : .largeType }

    func title(visible: Bool = false) -> String {
        switch self {
        case .reveal: visible ? "Hide" : "Reveal"
        case .largeType: "Show in Large Type"
        }
    }

    static func matching(_ characters: String?, modifiers: NSEvent.ModifierFlags) -> Self? {
        guard characters?.lowercased() == "p" else { return nil }
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        if flags == .command { return .reveal }
        if flags == [.command, .shift] { return .largeType }
        return nil
    }

    @MainActor
    static func binding(for title: String, in mainMenu: NSMenu?) -> (key: Character, flags: NSEvent.ModifierFlags)? {
        guard let mainMenu,
              let command = mainMenu.items.lazy.compactMap({ $0.submenu?.item(withTitle: title) }).first,
              command.isEnabled, !command.isHiddenOrHasHiddenAncestor,
              command.keyEquivalent.count == 1, let key = command.keyEquivalent.first,
              key.isLetter || key.isNumber
        else { return nil }
        var flags = command.keyEquivalentModifierMask
        guard flags.isSubset(of: [.control, .option, .shift, .command]),
              key.lowercased() != "l" || !flags.contains(.command) else { return nil }
        if key.isUppercase { flags.insert(.shift) }
        return (key, flags)
    }

    @MainActor
    static func available(for item: FfiVaultItem, store: VaultStore) -> [Self] {
        guard let selection = LargeTypePresentation(item: item, startingAt: nil, store: store) else { return [] }
        return selection.startsAtPrimary ? [.reveal, .largeType] : [.largeType]
    }
}

enum VaultWindowCommand: String, CaseIterable, Sendable {
    case website = "o"
    case edit = "e"
    case create = "n"
    case generator = "g"
    case openInMainWindow = "\r"

    var keys: String {
        self == .openInMainWindow ? "⇧↩" : "⌘" + rawValue.uppercased()
    }

    var accessibleKeys: String {
        self == .openInMainWindow ? "Shift-Return" : "Command-" + rawValue.uppercased()
    }

    var title: String {
        switch self {
        case .website: "Open Website"
        case .edit: "Edit Item"
        case .create: "New Item"
        case .generator: "Password Generator"
        case .openInMainWindow: "Open in Main Window"
        }
    }
}

@MainActor
struct VaultWindowTarget {
    weak var store: VaultStore?
    let session: UInt64
    let status: VaultStatus
    let version: VaultStore.ItemVersion?
    let authority: VaultSplitViewModel.PresentationAuthority
    let section: VaultSidebarSection

    init(store: VaultStore, model: VaultSplitViewModel, version: VaultStore.ItemVersion?) {
        self.store = store
        session = store.sessionEpoch
        status = store.status
        self.version = version
        authority = model.presentationAuthority
        section = model.selectedSection
    }

    func isCurrent(in store: VaultStore, model: VaultSplitViewModel) -> Bool {
        guard self.store === store, store.sessionEpoch == session, store.status == status,
              model.presentationAuthority == authority, model.selectedSection == section else { return false }
        guard let version else { return true }
        return store.itemVersion(for: version.itemId) == version
    }
}

@MainActor
@Observable
final class VaultPresentationState {
    enum WindowPhase: Equatable {
        case closed, bootstrapping(UUID), ready
    }

    struct Handoff: Equatable {
        enum Destination {
            case window(VaultWindowCommand, VaultWindowTarget)
            case detail(VaultItemCommand, VaultSplitViewModel.DetailTarget, requiresVerification: Bool)
        }

        let id = UUID()
        let destination: Destination

        var target: VaultSplitViewModel.DetailTarget? {
            guard case .detail(_, let target, _) = destination else { return nil }
            return target
        }

        var requiresVerification: Bool {
            guard case .detail(_, _, let required) = destination else { return false }
            return required
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id
        }
    }

    fileprivate(set) var windowPhase: WindowPhase = .ready
    fileprivate(set) var showsDetails = true

    @ObservationIgnored weak var menuState: VaultMenuState? {
        didSet {
            if oldValue !== menuState { oldValue?.windowRevision &+= 1 }
        }
    }
    @ObservationIgnored weak var largeTypePanel: NSWindow?
    @ObservationIgnored weak var environmentExport: EnvironmentExport?
    var primary: VaultSplitViewModel.DetailTarget?
    var handoff: Handoff?

    func reset() {
        primary = nil
        handoff = nil
    }
}

extension VaultSplitViewModel {
    func setDetailsVisible(_ visible: Bool, state: VaultMenuState? = nil) {
        guard presentation.showsDetails != visible else { return }
        retireNavigationActions(state)
        presentation.showsDetails = visible
    }

    func mainWindowClosed() {
        presentation.windowPhase = .closed
        presentation.showsDetails = true
        endDetailReveal()
    }

    func bootstrapMainWindow(in store: VaultStore) async {
        let id = UUID()
        presentation.windowPhase = .bootstrapping(id)
        endDetailReveal()
        try? await store.bootstrap()
        guard !Task.isCancelled, presentation.windowPhase == .bootstrapping(id) else { return }
        presentation.windowPhase = .ready
    }
}

enum VaultItemCommand: Equatable {
    case edit, duplicate, favorite, website, reveal, largeType, trash, restore, delete
    case move(String?)
}

struct VaultMenuTarget: Equatable {
    let version: VaultStore.ItemVersion
    let modelID: ObjectIdentifier
    let section: VaultSidebarSection
    let detailEpoch: Int
    let listRevision: UInt64
    let canDuplicate: Bool
    let canMove: Bool
    let inTrash: Bool
    let canDeletePermanently: Bool
    let favorite: Bool
    let folderID: String?
    let authorized: Bool
    let hasWebsite: Bool
    let presentations: [VaultPresentationAction]
    let copyFields: [VaultCopyField]

    var id: String { version.itemId }

    @MainActor
    func isCurrent(in store: VaultStore, model: VaultSplitViewModel) -> Bool {
        guard !model.listSelection.isMultiple, modelID == ObjectIdentifier(model), detailEpoch == model.detailRevealEpoch,
              section == model.selectedSection, listRevision == model.listRevision, store.itemVersion(for: id) == version
        else { return false }
        return !canDeletePermanently || store.confirmedTrashGeneration(for: version) != nil
    }

    func permits(_ action: VaultItemCommand) -> Bool {
        switch action {
        case .edit: !inTrash && authorized
        case .duplicate: !inTrash && authorized && canDuplicate
        case .favorite, .trash: !inTrash
        case .move(let id): canMove && folderID != id
        case .website: authorized && hasWebsite
        case .reveal: authorized && presentations.contains(.reveal)
        case .largeType: authorized && presentations.contains(.largeType)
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
        case trashSelection(VaultBatchTarget)
        case delete(VaultTrashRequest)
        case deleteFolder(VaultFolderTarget, VaultStore.FolderMembership)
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
        case .delete(let request):
            return request.isCurrent(in: store, model: model)
        case .trash(let target):
            return target.isCurrent(in: store, model: model)
        case .trashSelection(let target):
            return target.isCurrent(in: store, model: model) && target.changes(for: .trash).count == target.count
        case .deleteFolder(let target, let members):
            return target.isCurrent(in: store, model: model) && store.hasCurrentMembers(members, ofFolder: target.choice.id)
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

    struct PasswordHistory {
        let id: UUID
        let target: VaultSplitViewModel.DetailTarget
        let scroll: @MainActor () -> Void
    }

    var passwordHistory: PasswordHistory?
    var copyNotice: CopyNotice?
    var focusRevision: UInt64 = 0
    fileprivate(set) var windowRevision: UInt64 = 0
    let marker = VaultImportMarker(frame: .zero)
    fileprivate var staged: VaultMenuPrompt?
    fileprivate(set) var latest: UUID?
    fileprivate(set) var approved: UUID?
    var batchFailure: (version: VaultStore.ItemVersion, message: String)?
    var batchProgress: (version: VaultStore.ItemVersion, index: Int, total: Int)?
    var writing = false
    fileprivate var commandWindowFocused = false
    @ObservationIgnored var folderScope: VaultFolderScope?
    var folderForm: VaultFolderForm?

    var pending: VaultMenuPrompt? {
        guard let staged, staged.isCurrent else { return nil }
        return staged
    }

    var mainWindowFocused: Bool {
        guard let window = marker.window else { return false }
        return NSApp.isActive && NSApp.keyWindow === window && window.isKeyWindow
            && window.attachedSheet == nil && NSApp.modalWindow == nil
    }

    var blocksPresentation: Bool {
        writing || pending != nil || marker.window?.attachedSheet != nil
    }

    func retireNavigationActions() {
        marker.importer?.invalidate()
        copyNotice = nil
        staged = nil
        approved = nil
        latest = nil
        folderScope = nil
    }
}

@MainActor
struct VaultMenuContext {
    let store: VaultStore
    let model: VaultSplitViewModel
    let state: VaultMenuState
    private let session: UInt64
    private let openWebsite: (@MainActor (URL) -> Void)?
    let hasFocus: @MainActor () -> Bool

    init(
        store: VaultStore,
        model: VaultSplitViewModel,
        state: VaultMenuState,
        openWebsite: (@MainActor (URL) -> Void)? = nil,
        hasFocus: @escaping @MainActor () -> Bool
    ) {
        self.store = store
        self.model = model
        self.state = state
        self.session = store.sessionEpoch
        self.openWebsite = openWebsite
        self.hasFocus = hasFocus
    }

    var current: Bool {
        store.status == .unlocked && store.sessionEpoch == session
            && (!model.navigation.isBound || model.navigation.isCurrent(in: store))
    }

    @discardableResult
    func refreshCommandFocus() -> Bool {
        let focused = hasFocus()
        guard state.commandWindowFocused != focused else { return false }
        state.commandWindowFocused = focused
        if !focused { state.windowRevision &+= 1 }
        return focused
    }

    var focusedCommands: Self? {
        state.commandWindowFocused && mainWindowReady ? self : nil
    }

    var mainWindowReady: Bool {
        _ = state.commandWindowFocused
        return current && state.pending == nil && model.presentedEditorMode == nil && !model.isNewFolderSheetPresented
            && !model.isGeneratorPresented && model.pendingTrash == nil && hasFocus()
    }

    var canLock: Bool { mainWindowReady }

    var isAvailable: Bool {
        mainWindowReady && model.presentation.windowPhase == .ready && !state.writing
            && !store.isDeletingTrash && !model.isVerifyingReprompt
    }

    var editingText: Bool {
        (state.marker.window?.firstResponder as? NSTextView)?.isEditable == true
    }

    func sync() async {
        guard isAvailable, !store.syncInProgress else { return }
        await model.sync(store: store)
        reconcileFolderSelection()
    }

    func lock() async {
        guard canLock else { return }
        retirePresentation()
        try? await store.lock()
    }

    func retirePresentation() {
        state.focusRevision &+= 1
        model.retirePresentation()
    }

    private func retireInlinePresentationForExport() {
        state.focusRevision &+= 1
        model.retireInlinePresentation()
    }

    func mainWindowResigned() {
        state.windowRevision &+= 1
        if model.presentation.environmentExport?.panel != nil {
            retireInlinePresentationForExport()
            return
        }
        if model.presentation.largeTypePanel != nil, model.largeTypePage(store: store) != nil { return }
        retirePresentation()
    }

    func otherWindowFocused(_ window: NSWindow) {
        if let panel = model.presentation.environmentExport?.panel {
            if window === panel {
                retireInlinePresentationForExport()
            } else {
                retirePresentation()
            }
            return
        }
        if window !== model.presentation.largeTypePanel { retirePresentation() }
    }

    private func currentPasswordHistory(for target: VaultMenuTarget) -> VaultMenuState.PasswordHistory? {
        guard target.authorized, navigationAvailable, historyKeysAvailable, model.presentation.menuState === state,
              model.presentation.showsDetails, !folderSelectionNeedsRepair,
              let section = state.passwordHistory, section.target.version == target.version,
              model.isRevealed(section.target, store: store),
              let item = resolve(target), !item.passwordHistory.isEmpty else { return nil }
        return section
    }

    func passwordHistoryAction(on target: VaultMenuTarget?) -> (@MainActor () -> Void)? {
        guard let target, let window = state.marker.window,
              let id = currentPasswordHistory(for: target)?.id else { return nil }
        let windowRevision = state.windowRevision
        let focus = state.focusRevision
        let editor = model.editorGeneration
        let authority = model.presentationAuthority
        return { [weak window] in
            guard let window, window === state.marker.window, state.windowRevision == windowRevision,
                  state.focusRevision == focus,
                  model.editorGeneration == editor, model.presentationAuthority == authority,
                  let section = currentPasswordHistory(for: target), section.id == id else { return }
            section.scroll()
        }
    }

    func primaryVisible(on target: VaultMenuTarget?) -> Bool {
        guard let target, target.authorized, target.isCurrent(in: store, model: model),
              let primary = model.presentation.primary,
              primary.version == target.version, primary.detailRevealEpoch == target.detailEpoch else { return false }
        return model.isRevealed(primary, store: store)
    }

    var obsoletePresentation: VaultSplitViewModel.DetailTarget? {
        guard let target = model.presentation.primary ?? model.presentation.handoff?.target else { return nil }
        guard model.presentation.showsDetails, model.isCurrent(target, store: store),
              visibleItem(for: target.version) != nil else { return target }
        return nil
    }

    func discardObsoletePresentation(_ target: VaultSplitViewModel.DetailTarget) {
        guard obsoletePresentation == target else { return }
        if model.presentation.primary == target { model.presentation.primary = nil }
        if model.presentation.handoff?.target == target { model.presentation.handoff = nil }
    }

    func cancelHandoff(_ request: VaultPresentationState.Handoff) {
        guard request.requiresVerification, model.presentation.handoff == request,
              let target = request.target, model.isCurrent(target, store: store) else { return }
        model.presentation.handoff = nil
        if model.isVerifyingReprompt { model.endDetailReveal() }
    }

    func finishHandoff(_ request: VaultPresentationState.Handoff, verified: Bool? = nil) {
        guard model.presentation.handoff == request, model.presentation.windowPhase == .ready else { return }
        if let owner = model.presentation.menuState, owner !== state { return }
        switch request.destination {
        case .window(let command, let source):
            guard verified == nil else { return }
            guard current, source.isCurrent(in: store, model: model),
                  model.acceptsPresentation(in: store), !state.blocksPresentation else {
                model.presentation.handoff = nil
                return
            }
            guard hasFocus() else { return }
            model.presentation.handoff = nil
            finishWindowCommand(command, source: source)
        case .detail(let action, let detail, let requiresVerification):
            guard model.presentation.showsDetails else {
                model.presentation.handoff = nil
                return
            }
            if verified == nil, current, model.isCurrent(detail, store: store), !hasFocus() { return }
            guard isAvailable, model.isCurrent(detail, store: store),
                  let target = target(id: detail.version.itemId), target.version == detail.version,
                  model.largeTypePage(store: store) == nil
            else {
                model.presentation.handoff = nil
                return
            }
            if requiresVerification, verified == nil { return }
            model.presentation.handoff = nil
            guard !requiresVerification || verified == true, target.authorized else { return }
            if editingText, state.marker.window?.makeFirstResponder(nil) != true { return }
            perform(action, on: target, open: openWebsite)
        }
    }

    private func finishWindowCommand(_ command: VaultWindowCommand, source: VaultWindowTarget) {
        if editingText, state.marker.window?.makeFirstResponder(nil) != true { return }
        guard isAvailable, source.isCurrent(in: store, model: model) else { return }
        switch command {
        case .create:
            create()
        case .generator:
            openGenerator()
        case .openInMainWindow, .edit, .website:
            guard let version = source.version, let item = store.publishedItem(for: version.itemId),
                  item.deletedDate == nil else { return }
            model.openItemFromQuickAccess(id: version.itemId, in: store)
            guard command != .openInMainWindow, let target = target(id: version.itemId),
                  target.version == version, let detail = model.detailTarget(for: version.itemId, store: store),
                  detail.version == version else { return }
            let action: VaultItemCommand = command == .edit ? .edit : .website
            if target.authorized {
                perform(action, on: target, open: openWebsite)
            } else {
                model.presentation.handoff = .init(destination: .detail(action, detail, requiresVerification: true))
            }
        }
    }

    private func acceptsPresentationKey(_ event: NSEvent, on target: VaultMenuTarget, action: VaultItemCommand) -> Bool {
        let window = state.marker.window
        guard !event.isARepeat, window == nil || event.windowNumber == 0 || event.windowNumber == window?.windowNumber,
              model.selectedItemId?.utf8.elementsEqual(target.id.utf8) == true,
              VaultCopyFocus.allows(window?.firstResponder)
        else { return false }
        let key = event.charactersIgnoringModifiers
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags.isEmpty { return key == "\r" || key == "\u{3}" || key == " " }
        if let shortcut = VaultPresentationAction.matching(key, modifiers: flags) {
            return shortcut.command == action
        }
        let presentation: VaultPresentationAction = action == .reveal ? .reveal : .largeType
        let title = presentation.title(visible: primaryVisible(on: target))
        guard let binding = VaultPresentationAction.binding(for: title, in: NSApp.mainMenu) else { return false }
        return binding.key.lowercased() == key?.lowercased() && flags == binding.flags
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
        create(kind ?? VaultItemKind(section: model.selectedSection), notes: "")
    }

    func createEnvironmentNote(_ source: String) {
        create(.secureNote, notes: source)
    }

    private func create(_ kind: VaultItemKind, notes: String) {
        guard isAvailable else { return }
        var initialFolder: String?
        if case .folder(let id) = model.selectedSection {
            guard canManageFolders, store.folderChoice(id: id) != nil else { return }
            initialFolder = id
        }
        let mode = kind.mode
        mode.draft.notes = notes
        mode.draft.bind(to: store)
        mode.draft.setInitialFolder(initialFolder)
        model.presentedEditorMode = mode
    }

    func find() {
        guard isAvailable else { return }
        model.requestSearchFocus()
    }

    func go(to section: VaultSidebarSection) {
        guard navigationAvailable, model.isSidebarSectionVisible(section, in: store) else { return }
        if case .folder(let id) = section, store.folderChoice(id: id) == nil {
            return
        }
        model.bindNavigation(to: store)
        model.navigation.open(section, model: model, in: store, state: state)
    }

    private func visibleItem(for version: VaultStore.ItemVersion) -> FfiVaultItem? {
        guard current, model.containsRows([version], in: store) else { return nil }
        return store.publishedItem(for: version.itemId)
    }

    var visibleDetail: FfiVaultItem? {
        guard current, model.presentation.showsDetails, let item = model.selectedItem(in: store),
              let version = store.itemVersion(for: item.id), model.containsRows([version], in: store) else { return nil }
        return item
    }

    func rowTarget(for ids: Set<String>) -> VaultMenuTarget? {
        guard ids.count == 1 else { return nil }
        return target(id: ids.first)
    }

    func target(id: String?) -> VaultMenuTarget? {
        guard !model.listSelection.isMultiple, let id, let version = store.itemVersion(for: id),
              let item = visibleItem(for: version) else { return nil }
        return makeTarget(item, version: version)
    }

    private func makeTarget(_ item: FfiVaultItem, version: VaultStore.ItemVersion) -> VaultMenuTarget {
        let authorized = model.isRevealed(item, store: store)
        var presentations = authorized ? VaultPresentationAction.available(for: item, store: store) : []
        if !model.presentation.showsDetails { presentations.removeAll { $0 == .reveal } }
        return VaultMenuTarget(
            version: version,
            modelID: ObjectIdentifier(model),
            section: model.selectedSection,
            detailEpoch: model.detailRevealEpoch,
            listRevision: model.listRevision,
            canDuplicate: authorized && ItemEditorViewModel.supportsDuplicate(item, in: store),
            canMove: authorized && item.deletedDate == nil && item.organizationId == nil && item.collectionIds.isEmpty,
            inTrash: item.deletedDate != nil,
            canDeletePermanently: item.deletedDate != nil && store.canDeleteTrash && store.trashTarget(for: version) != nil,
            favorite: item.favorite,
            folderID: item.folderId,
            authorized: authorized,
            hasWebsite: authorized && VaultMenuTarget.website(for: item) != nil,
            presentations: presentations,
            copyFields: authorized || item.cipherType == .sshKey ? VaultCopyField.fields(for: item) : []
        )
    }

    func resolve(_ target: VaultMenuTarget) -> FfiVaultItem? {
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
        guard model.presentation.showsDetails, access.belongs(to: model), access.isCurrent,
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
        event: NSEvent? = nil,
        open: (@MainActor (URL) -> Void)? = nil
    ) -> Task<Void, Never>? {
        guard isAvailable, target.permits(action), let item = resolve(target) else { return nil }
        if let event, event.type == .keyDown,
           action == .edit || action == .duplicate || action == .website || action == .trash {
            let window = state.marker.window
            guard !event.isARepeat, window == nil || event.windowNumber == 0 || event.windowNumber == window?.windowNumber,
                  model.selectedItemId?.utf8.elementsEqual(target.id.utf8) == true,
                  VaultCopyFocus.allows(window?.firstResponder) else { return nil }
        }
        switch action {
        case .edit:
            model.selectedItemId = item.id
            guard store.itemVersion(for: item.id) == target.version,
                  model.beginEditing(item, store: store) else { return nil }
            model.presentedEditorMode?.draft.bind(to: store)
        case .duplicate:
            guard model.acceptsPresentation(in: store) else { return nil }
            if let owner = model.presentation.menuState, owner !== state { return nil }
            model.selectedItemId = item.id
            guard let access = VaultDetailAccess(store: store, model: model, item: item),
                  access.target.version == target.version,
                  let draft = ItemEditorViewModel(duplicating: access, store: store) else { return nil }
            model.presentedEditorMode = ItemEditorMode(id: "duplicate-\(UUID())", draft: draft, access: access)
        case .website:
            if let url = VaultMenuTarget.website(for: item) {
                open?(url)
            }
        case .reveal, .largeType:
            if let event, event.type == .keyDown, !acceptsPresentationKey(event, on: target, action: action) { return nil }
            if model.largeTypePage(store: store) != nil {
                if action == .largeType, model.selectedItemId == item.id {
                    model.dismissLargeType()
                }
                return nil
            }
            model.selectedItemId = item.id
            guard let access = VaultDetailAccess(store: store, model: model, id: item.id),
                  access.target.version == target.version, access.canReadFields else { return nil }
            if action == .reveal {
                access.togglePrimary()
            } else {
                model.showSelectedItemInLargeType(store: store)
            }
        case .trash:
            request(.trash(target))
        case .delete:
            guard let request = VaultTrashRequest(.item(target, folderScope), menu: self) else { return nil }
            requestPermanentDeletion(request, event: event)
        case .move(let id):
            guard let id else { return move(target, to: nil) }
            guard let folder = folderTarget(for: [.folder(id: id)]) else { return nil }
            return move(target, to: folder)
        case .favorite, .restore:
            return mutate(action, target: target)
        }
        return nil
    }

    func requestFolderDeletion(_ target: VaultFolderTarget) {
        guard canManageFolders, target.isCurrent(in: store, model: model) else { return }
        guard let members = store.members(ofFolder: target.choice.id) else {
            model.errorMessage = "Folder items could not be confirmed. Sync the vault before trying again."
            return
        }
        request(.deleteFolder(target, members))
    }

    private func deleteFolder(_ prompt: VaultMenuPrompt) -> Task<Void, Never> {
        Task {
            guard case .deleteFolder(let target, let members) = prompt.action, !Task.isCancelled,
                  state.latest == prompt.id, canManageFolders, prompt.isCurrent else { return }
            state.writing = true
            defer {
                state.writing = false
                if state.folderScope === target.scope { state.folderScope = nil }
            }
            model.errorMessage = nil
            do {
                try await store.deleteFolder(target.choice.folder, confirming: members)
                guard current else { return }
                let id = target.choice.id
                guard !store.folders.contains(where: { $0.id == id }), store.members(ofFolder: id)?.count == 0 else {
                    model.errorMessage = "Folder removal could not be confirmed. Sync the vault before trying again."
                    return
                }
                reconcileFolderSelection()
            } catch {
                if current {
                    model.errorMessage = "Folder removal could not be confirmed. Sync the vault before trying again."
                }
            }
        }
    }

    func requestSignOut() {
        guard isAvailable else { return }
        request(.signOut)
    }

    func requestSelectionTrash(_ target: VaultBatchTarget) {
        guard canApplyBatch(.trash, to: target) else { return }
        request(.trashSelection(target))
    }

    func requestPermanentDeletion(_ target: VaultTrashRequest, event: NSEvent? = nil) {
        if let event, event.type == .keyDown {
            guard !event.isARepeat, !event.modifierFlags.contains(.command),
                  event.windowNumber == 0 || event.windowNumber == state.marker.window?.windowNumber,
                  VaultCopyFocus.allows(state.marker.window?.firstResponder) else { return }
        }
        guard canManageFolders, target.isCurrent(in: store, model: model) else { return }
        request(.delete(target))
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
        case .trashSelection(let target):
            return target.count == 1 ? "Move 1 item to Trash?" : "Move \(target.count) items to Trash?"
        case .delete(let request):
            return request.title(in: store)
        case .deleteFolder(let target, _):
            return "Delete folder \"\(target.choice.title)\"?"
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
        state.staged = nil
        defer { state.approved = nil }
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
        case .deleteFolder:
            return deleteFolder(prompt)
        case .trashSelection(let target):
            return submitBatch(.trash, on: target, confirmation: prompt)
        case .delete(let request):
            return deleteConfirmedTrash(request, prompt: prompt)
        case .trash(let target):
            return model.dispatchRemoval(of: target.version, store: store, permanent: false) {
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
            case .move, .website, .reveal, .largeType, .edit, .duplicate, .trash, .delete:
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
