import AppKit
import Combine
import RealCoffeeKit
import SwiftUI

private struct VaultMenuKey: FocusedValueKey {
    typealias Value = VaultMenuContext
}

private struct VaultEditorKey: FocusedValueKey {
    typealias Value = ItemEditorSession
}

extension FocusedValues {
    var vaultEditor: ItemEditorSession? {
        get { self[VaultEditorKey.self] }
        set { self[VaultEditorKey.self] = newValue }
    }

    var vaultMenu: VaultMenuContext? {
        get { self[VaultMenuKey.self] }
        set { self[VaultMenuKey.self] = newValue }
    }
}

struct VaultWindowMarker: NSViewRepresentable {
    let marker: NSView

    func makeNSView(context: Context) -> NSView { marker }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
final class VaultCopyResponder: NSResponder, NSMenuItemValidation {
    var context: VaultMenuContext?
    private weak var attachedWindow: NSWindow?
    private var focusObservation: NSKeyValueObservation?
    private var validated: VaultMenuTarget?
    private weak var validatedItem: NSMenuItem?

    func attach(to newWindow: NSWindow?) {
        guard newWindow !== attachedWindow else { return }
        attachedWindow?.unlinkVaultResponder(self)
        var candidate = newWindow?.nextResponder
        while let importer = candidate as? VaultImportResponder {
            candidate = importer.nextResponder
        }
        if let existing = candidate as? VaultCopyResponder {
            existing.attach(to: nil)
        }
        attachedWindow = newWindow
        focusObservation = newWindow?.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.context?.state.focusRevision &+= 1 }
        }
        validated = nil
        validatedItem = nil
        nextResponder = newWindow?.nextResponder
        newWindow?.nextResponder = self
    }

    private var current: (VaultMenuContext, VaultMenuTarget, VaultCopyField)? {
        guard let window = attachedWindow, let menu = context,
              menu.state.marker.window === window, menu.isAvailable,
              let target = menu.target(id: menu.model.selectedItemId),
              let field = target.copyFields.first(where: { $0.shortcut == .primary }),
              menu.canCopy(field, on: target)
        else { return nil }
        return (menu, target, field)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(NSText.copy(_:)) else { return false }
        validatedItem = menuItem
        validated = current?.1
        return validated != nil
    }

    @objc func copy(_ sender: Any?) {
        guard let (menu, target, field) = current else { return }
        if let item = sender as? NSMenuItem, item === validatedItem, validated != target { return }
        menu.copy(field, on: target)
    }
}

struct VaultCopyBridge: NSViewRepresentable {
    let menu: VaultMenuContext

    final class Anchor: NSView {
        let responder = VaultCopyResponder()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            responder.attach(to: window)
        }
    }

    func makeNSView(context: Context) -> Anchor {
        Anchor()
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.responder.context = menu
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.responder.context = nil
        view.responder.attach(to: nil)
    }
}

@MainActor
final class VaultMenuTitle: NSObject {
    static let shared = VaultMenuTitle()

    private var scheduled = false

    private override init() {
        super.init()
        let center = NotificationCenter.default
        for name in [NSApplication.didFinishLaunchingNotification, NSWindow.didBecomeKeyNotification,
                     NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            center.addObserver(self, selector: #selector(schedule(_:)), name: name, object: nil)
        }
    }

    @objc private func schedule(_ notification: Notification) {
        guard !scheduled, let application = NSApp else { return }
        if let menu = notification.object as? NSMenu, menu !== application.mainMenu,
           menu.supermenu !== application.mainMenu {
            return
        }
        scheduled = true
        DispatchQueue.main.async {
            Self.apply(to: NSApp.mainMenu)
            self.scheduled = false
        }
    }

    static func apply(to bar: NSMenu?) {
        guard let bar else { return }
        for entry in bar.items {
            guard let menu = entry.submenu else { continue }
            if entry === bar.items.first,
               menu.items.contains(where: { $0.keyEquivalent == "q" && $0.keyEquivalentModifierMask == .command }) {
                if menu.title != "Real Coffee" { menu.title = "Real Coffee" }
                if entry.title != "Real Coffee" { entry.title = "Real Coffee" }
                continue
            }
            let commands = menu.items.filter { $0.keyEquivalent.lowercased() == "n" }
            if commands.contains(where: { $0.keyEquivalent == "n" && $0.keyEquivalentModifierMask == .command }),
               commands.contains(where: { $0.keyEquivalentModifierMask == [.command, .shift]
                   || $0.keyEquivalent == "N" && $0.keyEquivalentModifierMask == .command }) {
                if menu.title != "Vault" { menu.title = "Vault" }
                if entry.title != "Vault" { entry.title = "Vault" }
            }
        }
    }
}

extension VaultMenuContext {
    var detailsTitle: String {
        model.presentation.showsDetails ? "Hide Details" : "Show Details"
    }

    private var canToggleDetails: Bool {
        guard isAvailable, ownsSelection, model.acceptsPresentation(in: store),
              !selectionNeedsRepair, !folderSelectionNeedsRepair else { return false }
        guard let handoff = model.presentation.handoff else { return true }
        return model.presentation.showsDetails && handoff.requiresVerification
    }

    var toggleDetails: (@MainActor () -> Void)? {
        guard canToggleDetails else { return nil }
        let visible = model.presentation.showsDetails
        let version = model.selectedItemId.flatMap { store.itemVersion(for: $0) }
        let target = VaultWindowTarget(store: store, model: model, version: version)
        let revision = model.listRevision
        let windowRevision = state.windowRevision
        let focus = state.focusRevision
        let editor = model.editorGeneration
        let handoff = model.presentation.handoff
        return { [weak window = state.marker.window] in
            guard window === state.marker.window, state.windowRevision == windowRevision,
                  state.focusRevision == focus,
                  canToggleDetails, target.isCurrent(in: store, model: model),
                  revision == model.listRevision, editor == model.editorGeneration,
                  handoff == model.presentation.handoff else { return }
            if model.selectedSection == .watchtower && model.searchQuery.isEmpty {
                model.navigation.preserveViewport(in: store)
            }
            model.setDetailsVisible(!visible, state: state)
        }
    }

    var showCountsBinding: Binding<Bool> {
        let revision = state.windowRevision
        return Binding(
            get: { model.showsSidebarCounts },
            set: { value in
                guard revision == state.windowRevision, navigationAvailable else { return }
                model.showsSidebarCounts = value
            }
        )
    }

    var canGroupByType: Bool { navigationAvailable && !store.syncInProgress }

    var groupByTypeBinding: Binding<Bool> {
        let revision = state.windowRevision
        return Binding(
            get: { model.groupsByType },
            set: { value in
                guard revision == state.windowRevision, canGroupByType,
                      model.groupsByType != value else { return }
                if model.selectedSection != .watchtower || !model.searchQuery.isEmpty {
                    model.navigation.preserveViewport(in: store)
                }
                model.groupsByType = value
            }
        )
    }

    var showWebsiteIconsBinding: Binding<Bool> {
        Binding(
            get: { store.showWebsiteIcons },
            set: { value in
                guard isAvailable else { return }
                store.showWebsiteIcons = value
            }
        )
    }

    var compactListBinding: Binding<Bool> {
        let revision = state.windowRevision
        return Binding(
            get: { model.usesCompactList },
            set: { value in
                guard revision == state.windowRevision, navigationAvailable else { return }
                model.usesCompactList = value
            }
        )
    }
}

struct VaultCommands: Commands {
    @FocusedValue(\.vaultMenu) private var menu
    @FocusedValue(\.vaultEditor) private var editor
    let quickAccessShortcut: String
    let showQuickAccess: (@MainActor () -> Void)?
    let helpMenu: HelpMenu

    private var available: Bool { menu?.isAvailable == true }

    var body: some Commands {
        let activeEditor = editor
        let selectedFolder = menu?.selectedFolder
        let toggleDetails = menu?.toggleDetails
        CommandGroup(replacing: .newItem) {
            Button("New Item") { menu?.create() }
                .keyboardShortcut(VaultWindowCommand.create.shortcut)
                .disabled(!available)
            Menu("New") {
                NewVaultItems(menu: menu)
            }
            .disabled(!available)
            Button("New Folder…") { menu?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(menu?.canManageFolders != true)
            if let activeEditor {
                Divider()
                Button("Save") { activeEditor.save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!activeEditor.permits(.save))
                Button("Cancel Editing") { activeEditor.cancel() }
                    .keyboardShortcut(activeEditor.permits(.cancel) ? .cancelAction : nil)
                    .disabled(!activeEditor.permits(.cancel))
            }
            Divider()
            VaultFolderActions(menu: menu, target: selectedFolder)
            Divider()
            Button("Sync Now") {
                guard let menu else { return }
                Task { await menu.sync() }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!available || menu?.store.syncInProgress == true)
            EmptyTrashButton(menu: menu)
            Button("Lock Vault") {
                if let activeEditor {
                    Task { await activeEditor.lock() }
                } else if let menu {
                    Task { await menu.lock() }
                }
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(!(activeEditor?.permits(.lock) ?? menu?.canLock ?? false))
            Button("Sign Out…") { menu?.requestSignOut() }
                .disabled(!available)
        }

        CommandGroup(after: .textEditing) {
            Button("Find in Vault") { menu?.find() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!available)
            Button("Clear Clipboard") { menu?.clearClipboard() }
                .disabled(!available)
        }

        CommandGroup(replacing: .printItem) {}

        SidebarCommands()
        ToolbarCommands()
        CommandGroup(after: .sidebar) {
            Button(menu?.detailsTitle ?? "Show Details") { toggleDetails?() }
                .disabled(toggleDetails == nil)
            Menu("Sort") {
                VaultSortOptions(menu: menu)
            }
            .disabled(!available)
            Toggle("Group by Type", isOn: menu?.groupByTypeBinding ?? .constant(false))
                .disabled(menu?.canGroupByType != true)
            Toggle("Hide Empty Categories", isOn: Binding(
                get: { menu?.model.hidesEmptyCategories ?? true },
                set: { menu?.hideEmpty($0) }
            ))
            .disabled(!available)
            Toggle("Show Counts", isOn: menu?.showCountsBinding ?? .constant(true))
                .disabled(menu?.navigationAvailable != true)
            Toggle("Show Website Icons", isOn: menu?.showWebsiteIconsBinding ?? .constant(false))
                .disabled(!available)
            Toggle("Compact List", isOn: menu?.compactListBinding ?? .constant(false))
                .disabled(menu?.navigationAvailable != true)
            Menu("Go To") {
                VaultDestinations(menu: menu)
            }
            .disabled(menu?.navigationAvailable != true)
            Divider()
            ForEach(VaultHistoryDirection.allCases, id: \.self) { direction in
                Button(direction.title) {
                    menu?.navigate(direction, event: NSApp.currentEvent)
                }
                .keyboardShortcut(menu?.historyKeysAvailable == true ? direction.shortcut : nil)
                .disabled(menu?.canNavigate(direction) != true)
            }
        }

        CommandMenu("Item") {
            VaultItemActions(
                menu: menu, target: menu?.target(id: menu?.model.selectedItemId),
                batch: menu?.batchTarget(), shortcuts: true
            )
            if let activeEditor {
                Divider()
                if let title = activeEditor.websiteTitle {
                    Button(title) { activeEditor.addWebsite() }
                        .disabled(!activeEditor.permits(.addWebsite))
                }
                Button("Add Custom Field") { activeEditor.addField() }
                    .disabled(!activeEditor.permits(.addField))
            }
        }

        CommandGroup(before: .windowArrangement) {
            Button("Quick Access (\(quickAccessShortcut))") {
                guard available else { return }
                showQuickAccess?()
            }
            .disabled(!available || showQuickAccess == nil)
            Button("Password Generator") {
                if let activeEditor {
                    activeEditor.openGenerator()
                } else {
                    menu?.openGenerator()
                }
            }
            .keyboardShortcut(VaultWindowCommand.generator.shortcut)
            .disabled(!(activeEditor?.permits(.generator) ?? available))
            Button("Watchtower") { menu?.go(to: .watchtower) }
                .disabled(menu?.navigationAvailable != true)
        }

        CommandGroup(replacing: .help) {
            helpMenu
        }
    }
}

struct VaultFolderActions: View {
    let menu: VaultMenuContext?
    let target: VaultFolderTarget?

    var body: some View {
        Button("Rename Folder…") {
            if let target { menu?.renameFolder(target) }
        }
        .disabled(target == nil || menu?.canManageFolders != true)
        Button("Delete Folder…") {
            if let target { menu?.requestFolderDeletion(target) }
        }
        .disabled(target == nil || menu?.canManageFolders != true)
    }
}

struct NewVaultItems: View {
    let menu: VaultMenuContext?

    var body: some View {
        ForEach(VaultItemKind.allCases, id: \.self) { kind in
            Button {
                menu?.create(kind)
            } label: {
                Label(kind.rawValue, systemImage: kind.symbol)
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

struct VaultSortOptions: View {
    let menu: VaultMenuContext?

    var body: some View {
        Picker("Sort By", selection: Binding(
            get: { menu?.model.sortKeySelection ?? .mostUsed },
            set: { menu?.sort(by: $0) }
        )) {
            Text("Most Used").tag(VaultItemSort.Key.mostUsed)
            Text("Name").tag(VaultItemSort.Key.name)
            Text("Date Modified").tag(VaultItemSort.Key.modified)
            Text("Date Created").tag(VaultItemSort.Key.created)
        }
        .pickerStyle(.inline)
        Divider()
        Picker("Order", selection: Binding(
            get: { menu?.model.itemListSort.ascending ?? false },
            set: { menu?.sort(ascending: $0) }
        )) {
            Text("Ascending").tag(true)
            Text("Descending").tag(false)
        }
        .pickerStyle(.inline)
    }
}

struct VaultDestination: Identifiable {
    let id: VaultSidebarSection
    let title: String
    let symbol: String

    static let categories = [
        VaultDestination(id: .allItems, title: "All Items", symbol: "tray.full"),
        VaultDestination(id: .favorites, title: "Favorites", symbol: "star"),
        VaultDestination(id: .logins, title: "Logins", symbol: "person.badge.key"),
        VaultDestination(id: .apiCredentials, title: "API Credentials", symbol: "key.horizontal"),
        VaultDestination(id: .cards, title: "Cards", symbol: "creditcard"),
        VaultDestination(id: .identities, title: "Identities", symbol: "person.text.rectangle"),
        VaultDestination(id: .secureNotes, title: "Secure Notes", symbol: "note.text"),
        VaultDestination(id: .environments, title: "Environments", symbol: "chevron.left.forwardslash.chevron.right"),
        VaultDestination(id: .sshKeys, title: "SSH Keys", symbol: "terminal.fill"),
    ]
}

private struct VaultDestinations: View {
    let menu: VaultMenuContext?

    var body: some View {
        ForEach(VaultDestination.categories) { destination in
            if let menu, menu.model.isSidebarSectionVisible(destination.id, in: menu.store) {
                Button(destination.title) { menu.go(to: destination.id) }
            }
        }
        Button("Watchtower") { menu?.go(to: .watchtower) }
        if let menu, menu.canManageFolders, !menu.store.folders.isEmpty {
            Divider()
            ForEach(menu.folderDestinations, id: \.choice.id) { target in
                Button(target.choice.title) {
                    guard target.isCurrent(in: menu.store, model: menu.model) else { return }
                    menu.go(to: .folder(id: target.choice.id))
                }
            }
        }
        Divider()
        Button("Trash") { menu?.go(to: .trash) }
    }
}

private extension VaultCopyShortcut {
    var itemKey: KeyboardShortcut? {
        switch self {
        case .primary: nil
        case .secondary: KeyboardShortcut("c", modifiers: [.command, .shift])
        case .tertiary: KeyboardShortcut("c", modifiers: [.command, .option])
        }
    }
}

extension VaultWindowCommand {
    var shortcut: KeyboardShortcut {
        if self == .openInMainWindow { return KeyboardShortcut(.return, modifiers: .shift) }
        return KeyboardShortcut(KeyEquivalent(Character(rawValue)), modifiers: .command)
    }
}

extension VaultPresentationAction {
    var shortcut: KeyboardShortcut {
        switch self {
        case .reveal: KeyboardShortcut("p", modifiers: .command)
        case .largeType: KeyboardShortcut("p", modifiers: [.command, .shift])
        }
    }
}

struct VaultItemActions: View {
    static let duplicateShortcut = KeyboardShortcut("d", modifiers: .command)
    let menu: VaultMenuContext?
    let target: VaultMenuTarget?
    let batch: VaultBatchTarget?
    let shortcuts: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        let enabled = menu?.canUse(target) == true
        actions.disabled(!enabled)
        if let menu, let batch {
            VaultBatchActions(menu: menu, target: batch, shortcuts: shortcuts)
        } else {
            management.disabled(!enabled)
        }
    }

    @ViewBuilder
    private var actions: some View {
        button("Edit Item…", .edit, key: VaultWindowCommand.edit.shortcut)
        button("Duplicate", .duplicate, key: Self.duplicateShortcut)
        if let menu, let target, !target.copyFields.isEmpty {
            Divider()
            ForEach(target.copyFields, id: \.self) { field in
                Button(field.command) {
                    menu.copy(field, on: target, clickedRow: !shortcuts)
                }
                .help(field.hint)
                .keyboardShortcut(shortcuts ? field.shortcut.itemKey : nil)
                .disabled(!menu.canCopy(field, on: target, clickedRow: !shortcuts))
            }
            Divider()
        }
        presentation(.reveal)
        presentation(.largeType)
        let history = menu?.passwordHistoryAction(on: target)
        Button("Password History") { history?() }
            .disabled(history == nil)
        button("Open Website", .website, key: VaultWindowCommand.website.shortcut)
        Divider()
    }

    @ViewBuilder
    private var management: some View {
        button(target?.favorite == true ? "Remove from Favorites" : "Add to Favorites", .favorite)
        Menu("Move to Folder") {
            button("No Folder", .move(nil))
            if let menu, menu.canManageFolders, let target, target.canMove {
                let destinations = menu.folderDestinations
                if !destinations.isEmpty {
                    Divider()
                    ForEach(destinations, id: \.choice.id) { destination in
                        Button {
                            menu.move(target, to: destination)
                        } label: {
                            Label(destination.choice.title, systemImage: "folder")
                        }
                        .disabled(!target.permits(.move(destination.choice.id)))
                    }
                }
                Divider()
                Button("New Folder…") { menu.newFolder(moving: target) }
            }
        }
        .disabled(menu?.canManageFolders != true || target?.canMove != true)
        Divider()
        if target?.inTrash != true {
            button("Move to Trash…", .trash, key: KeyboardShortcut(.delete, modifiers: .command))
        } else {
            button("Restore", .restore)
            button("Delete Permanently…", .delete)
        }
    }

    private func presentation(_ action: VaultPresentationAction) -> some View {
        let visible = menu?.primaryVisible(on: target) == true
        return Button(action.title(visible: visible)) {
            guard let menu, let target else { return }
            if action == .reveal, menu.primaryVisible(on: target) != visible { return }
            menu.perform(action.command, on: target, event: shortcuts ? NSApp.currentEvent : nil)
        }
        .keyboardShortcut(shortcuts ? action.shortcut : nil)
        .disabled(menu?.isAvailable != true || target?.permits(action.command) != true)
    }

    private func button(_ title: String, _ action: VaultItemCommand, key: KeyboardShortcut? = nil) -> some View {
        Button(title) {
            guard let menu, let target else { return }
            if shortcuts, menu.editingText, NSApp.currentEvent?.type == .keyDown { return }
            menu.perform(action, on: target, event: shortcuts ? NSApp.currentEvent : nil) { url in openURL(url) }
        }
        .keyboardShortcut(shortcuts && menu?.editingText != true ? key : nil)
        .disabled(menu?.isAvailable != true || target?.permits(action) != true)
    }
}

private struct VaultBatchActions: View {
    let menu: VaultMenuContext
    let target: VaultBatchTarget
    let shortcuts: Bool

    var body: some View {
        if target.inTrash {
            button("Restore", .restore)
            let request = menu.permanentDeletionTarget(target)
            Button("Delete Permanently…", role: .destructive) {
                guard let request else { return }
                menu.requestPermanentDeletion(request, event: shortcuts ? NSApp.currentEvent : nil)
            }
            .disabled(request == nil)
        } else {
            button("Add to Favorites", .favorite(true))
            button("Remove from Favorites", .favorite(false))
            Menu("Move to Folder (\(target.count))") {
                button("No Folder", .move(nil))
                if target.canMove {
                    let destinations = menu.folderDestinations
                    if !destinations.isEmpty {
                        Divider()
                        ForEach(destinations, id: \.choice.id) { destination in
                            button(destination.choice.title, .move(destination))
                        }
                    }
                    Divider()
                    Button("New Folder…") { menu.newFolder(moving: target) }
                }
            }
            .disabled(!target.canMove || !menu.canManageFolders)
            Divider()
            button("Move to Trash…", .trash, key: KeyboardShortcut(.delete, modifiers: .command))
        }
    }

    private func button(_ title: String, _ command: VaultBatchCommand, key: KeyboardShortcut? = nil) -> some View {
        let count = target.changes(for: command).count
        return Button(count == 0 ? title : "\(title) (\(count))") {
            menu.perform(command, on: target, event: shortcuts ? NSApp.currentEvent : nil)
        }
        .keyboardShortcut(shortcuts && !menu.editingText ? key : nil)
        .disabled(count == 0 || !menu.canManageFolders)
    }
}

struct VaultPresentationFocus: ViewModifier {
    let menu: VaultMenuContext

    func body(content: Content) -> some View {
        let center = NotificationCenter.default
        let handoff = menu.model.presentation.handoff
        return content
            .onAppear {
                menu.model.presentation.menuState = menu.state
            }
            .task(id: handoff) {
                guard let handoff else { return }
                await Task.yield()
                if !Task.isCancelled { menu.finishHandoff(handoff) }
            }
            .onChange(of: menu.obsoletePresentation, initial: true) { _, target in
                if let target { menu.discardObsoletePresentation(target) }
            }
            .onReceive(center.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
                guard let window = menu.state.marker.window, let key = notification.object as? NSWindow else { return }
                if key === window {
                    resume()
                } else {
                    menu.otherWindowFocused(key)
                }
            }
            .onReceive(center.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                resume()
            }
            .onReceive(center.publisher(for: NSWindow.didResignKeyNotification)) { notification in
                guard let window = notification.object as? NSWindow, window === menu.state.marker.window else { return }
                menu.mainWindowResigned()
            }
            .onReceive(center.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                menu.retirePresentation()
            }
            .onDisappear {
                guard menu.model.presentation.menuState === menu.state else { return }
                menu.retirePresentation()
                menu.model.presentation.menuState = nil
            }
    }

    private func resume() {
        if let request = menu.model.presentation.handoff { menu.finishHandoff(request) }
    }
}

struct VaultMenuConfirmation: ViewModifier {
    let menu: VaultMenuContext
    @State private var displayed: NSAlert?

    private static let focusChanges = Publishers.MergeMany([
        NSApplication.didUpdateNotification,
        NSApplication.didBecomeActiveNotification,
        NSApplication.didResignActiveNotification,
        NSWindow.didBecomeKeyNotification,
        NSWindow.didResignKeyNotification,
        NSWindow.didEndSheetNotification,
    ].map { NotificationCenter.default.publisher(for: $0) })

    func body(content: Content) -> some View {
        let pending = menu.state.pending
        let title = pending.flatMap { menu.title(for: $0) }
        let invalidated = title == nil ? pending : nil
        return content
            .onChange(of: pending) { previous, next in
                dismissSheet()
                if let previous { menu.cancel(previous) }
                if let next { present(next) }
            }
            .onChange(of: invalidated, initial: true) { _, stale in
                if let stale { menu.cancel(stale) }
            }
            .onAppear { menu.refreshCommandFocus() }
            .onReceive(Self.focusChanges) { updateFocus($0) }
            .onDisappear { cancel() }
    }

    private func updateFocus(_ notification: Notification) {
        let regainedFocus = menu.refreshCommandFocus()
        switch notification.name {
        case NSApplication.didUpdateNotification where regainedFocus:
            menu.resumeConfirmation()
        case NSWindow.didEndSheetNotification:
            guard let parent = notification.object as? NSWindow, parent === menu.state.marker.window else { return }
            menu.resumeConfirmation()
        case NSWindow.didBecomeKeyNotification:
            guard menu.state.pending != nil, let key = notification.object as? NSWindow else { return }
            if key === menu.state.marker.window {
                menu.resumeConfirmation()
            } else if key !== displayed?.window {
                cancel()
            }
        case NSApplication.didResignActiveNotification:
            cancel()
        default:
            break
        }
    }

    private func present(_ prompt: VaultMenuPrompt) {
        guard let window = menu.state.marker.window, menu.state.mainWindowFocused,
              let title = menu.title(for: prompt) else {
            menu.cancel(prompt)
            return
        }
        let alert = prompt.alert(title: title)
        displayed = alert
        alert.beginSheetModal(for: window) { [weak alert, weak window] response in
            guard let alert, displayed === alert else { return }
            displayed = nil
            guard let window, window === menu.state.marker.window, response == .alertSecondButtonReturn else {
                menu.cancel(prompt)
                return
            }
            menu.confirm(prompt)
        }
    }

    private func dismissSheet() {
        guard let alert = displayed else { return }
        displayed = nil
        let sheet = alert.window
        sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
    }

    private func cancel() {
        if let pending = menu.state.pending {
            menu.cancel(pending)
        }
        dismissSheet()
    }
}

extension VaultMenuPrompt {
    @MainActor
    func alert(title: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let confirm = alert.addButton(withTitle: command)
        confirm.hasDestructiveAction = true
        if case .delete = action {
            confirm.keyEquivalent = ""
            alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
            alert.window.initialFirstResponder = cancel
        }
        return alert
    }

    var command: String {
        switch action {
        case .trash, .trashSelection: "Move to Trash"
        case .delete(let request): request.emptyingTrash ? "Empty Trash" : "Delete Permanently"
        case .deleteFolder: "Delete Folder"
        case .signOut: "Sign Out"
        }
    }

    var message: String {
        switch action {
        case .trash: "You can restore it from Trash."
        case .trashSelection(let target):
            target.count == 1 ? "You can restore it from Trash." : "You can restore these items from Trash."
        case .delete(let request): request.message
        case .deleteFolder(_, let members):
            members.count == 1
                ? "1 item will be kept. Only the folder will be removed."
                : "\(members.count) items will be kept, including any in Trash. Only the folder will be removed."
        case .signOut: "Local encrypted vault data and saved biometric keys on this Mac will be cleared."
        }
    }
}
