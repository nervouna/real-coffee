import RealCoffeeKit
import SwiftUI
import UniformTypeIdentifiers

struct MainVaultView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Environment(\.openURL) private var openURL
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isSidebarFocused: Bool
    @FocusState private var isListFocused: Bool
    @State private var menuState = VaultMenuState()
    @State private var editor: ItemEditorSession?

    private struct NavigationIdentity: Hashable {
        let store: ObjectIdentifier
        let model: ObjectIdentifier
        let session: UInt64
    }

    private var navigationIdentity: NavigationIdentity {
        NavigationIdentity(
            store: ObjectIdentifier(store), model: ObjectIdentifier(splitViewModel), session: store.sessionEpoch
        )
    }

    private struct EditorIdentity: Equatable {
        let navigation: NavigationIdentity
        let draft: ObjectIdentifier
    }

    private var editorIdentity: EditorIdentity? {
        guard let mode = splitViewModel.presentedEditorMode else { return nil }
        return EditorIdentity(navigation: navigationIdentity, draft: ObjectIdentifier(mode.draft))
    }

    private var menu: VaultMenuContext {
        VaultMenuContext(
            store: store, model: splitViewModel, state: menuState,
            openWebsite: { [openURL] url in openURL(url) }
        ) { [weak menuState] in
            menuState?.mainWindowFocused == true
        }
    }

    var body: some View {
        Group {
            if menu.current { vault }
        }
        .onChange(of: navigationIdentity, initial: true) {
            splitViewModel.bindNavigation(to: store)
        }
    }

    private var vault: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            let showsDetails = splitViewModel.presentation.showsDetails
            HSplitView {
                contentColumn
                    .frame(minWidth: 240, idealWidth: 290, maxWidth: showsDetails ? 380 : .infinity)
                if showsDetails {
                    detailColumn
                        .frame(minWidth: 248, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    sortMenu
                }
            }
        }
        .background {
            VaultImportBridge(menu: menu)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            VaultCopyBridge(menu: menu)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onDrop(of: [.fileURL], delegate: VaultEnvironmentDrop(menu: menu))
        .onDisappear {
            menuState.marker.importer?.invalidate()
            if splitViewModel.presentation.menuState === menuState { store.trashDeletion?.stop() }
        }
        .focusedSceneValue(\.vaultMenu, menu.focusedCommands)
        .focusedSceneValue(\.vaultEditor, editor)
        .modifier(VaultPresentationFocus(menu: menu))
        .modifier(VaultMenuConfirmation(menu: menu))
        .onAppear {
            splitViewModel.refreshUsageSnapshot(in: store)
        }
        .onChange(of: splitViewModel.searchFocusRequestToken) { _, _ in
            isSearchFocused = true
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    NewVaultItems(menu: menu)
                } label: {
                    Label("New Item", systemImage: "plus")
                }
                .accessibilityIdentifier("VaultNewItem")

                Button {
                    menu.openGenerator()
                } label: {
                    Label("Generator", systemImage: "wand.and.stars")
                }
                .help("Open Password & Passphrase Generator")

                Button {
                    let context = menu
                    Task { await context.sync() }
                } label: {
                    Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(store.syncInProgress || store.isDeletingTrash)
                .help("Sync Vault")

                Button {
                    let context = menu
                    Task { await context.lock() }
                } label: {
                    Label("Lock", systemImage: "lock.fill")
                }
                .help("Lock Vault (⌘L)")
            }
        }
        .sheet(item: folderPresentation) { form in
            VaultFolderSheet(menu: menu, form: form)
        }
        .onChange(of: menu.folderForm?.id, initial: true) { _, id in
            if id == nil, let form = menuState.folderForm { menu.cancel(form) }
        }
        .onDisappear {
            if let form = menuState.folderForm { menu.cancel(form) }
        }
        .onChange(of: menu.folderSelectionNeedsRepair, initial: true) { _, needed in
            if needed { menu.reconcileFolderSelection() }
        }
        .onChange(of: menu.selectionNeedsRepair, initial: true) { _, needed in
            if needed, menu.selectionNeedsRepair { splitViewModel.selectedItemId = nil }
        }
        .sheet(isPresented: $splitViewModel.isGeneratorPresented) {
            GeneratorView(store: store)
        }
        .onChange(of: editorIdentity, initial: true) {
            editor = splitViewModel.presentedEditorMode.map { mode in
                ItemEditorSession(store: store, model: splitViewModel, mode: mode, initialFolderId: activeFolderId)
            }
        }
        .sheet(item: ItemEditorSheet.presentation($editor)) { session in
            ItemEditorSheet(session: session)
        }
    }

    private var folderPresentation: Binding<VaultFolderForm?> {
        let context = menu
        let form = context.folderForm
        return Binding(
            get: { context.folderForm },
            set: { next in
                if next == nil, let form, !context.state.writing { context.cancel(form) }
            }
        )
    }

    private var activeFolderId: String? {
        if case .folder(let id) = splitViewModel.selectedSection {
            return id
        }
        return nil
    }

    private var sidebar: some View {
        List(selection: menu.sidebarSelection) {
            Section("Vault") {
                ForEach(VaultDestination.categories) { destination in
                    sidebarRow(destination.id, title: destination.title, systemImage: destination.symbol)
                }
            }

            Section("Security") {
                sidebarRow(.watchtower, title: "Watchtower", systemImage: "shield.lefthalf.filled")
            }

            Section {
                ForEach(store.folderChoices) { folder in
                    sidebarRow(.folder(id: folder.id), title: folder.title, systemImage: "folder")
                }
            } header: {
                HStack {
                    Text("Folders")
                    Spacer()
                    Button {
                        menu.newFolder()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!menu.canManageFolders)
                    .help("Create Folder")
                }
            }

            Section {
                sidebarRow(.trash, title: "Trash", systemImage: "trash")
            }
        }
        .listStyle(.sidebar)
        .focused($isSidebarFocused)
        .onKeyPress(.return, phases: .down) { press in
            let renamed = menu.renameFocusedFolder(sidebarFocused: isSidebarFocused, modifiers: press.modifiers)
            return renamed ? .handled : .ignored
        }
        .contextMenu(forSelectionType: VaultSidebarSection.self) { sections in
            if let target = menu.folderTarget(for: sections) {
                Button("New Item in Folder") { menu.create(in: target) }
                Button("New Folder…") { menu.newFolder() }
                Divider()
                VaultFolderActions(menu: menu, target: target)
            } else if sections == [.trash] {
                EmptyTrashButton(menu: menu)
            } else if sections.isEmpty {
                Button("New Folder…") { menu.newFolder() }
                    .disabled(!menu.canManageFolders)
            }
        }
        .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
    }

    private func sidebarRow(
        _ section: VaultSidebarSection,
        title: String,
        systemImage: String
    ) -> some View {
        Group {
            if splitViewModel.isSidebarSectionVisible(section, in: store) {
                let count = splitViewModel.sidebarCount(for: section, in: store)
                sidebarLabel(title: title, systemImage: systemImage, count: count)
                    .tag(section)
            }
        }
    }

    private func sidebarLabel(title: String, systemImage: String, count: Int?) -> some View {
        Label {
            HStack {
                NativeLabel(text: title)
                Spacer()
                if let count {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: systemImage)
        }
    }

    private var contentColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                let search = menu.searchBinding
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search vault", text: search)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .id(navigationIdentity)
                if !splitViewModel.searchQuery.isEmpty {
                    Button {
                        search.wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            let displayed = splitViewModel.filteredItems(in: store)
            if splitViewModel.selectedSection == .watchtower && splitViewModel.searchQuery.isEmpty {
                if splitViewModel.presentation.showsDetails {
                    ContentColumnPlaceholder(
                        title: "Watchtower Audit",
                        systemImage: "shield.checkerboard",
                        description: Text("Inspect findings in the detail pane and click any login to jump to it.")
                    )
                } else {
                    WatchtowerView(menu: menu)
                }
            } else if displayed.isEmpty {
                ContentColumnPlaceholder(
                    title: splitViewModel.searchQuery.isEmpty ? "No Items" : "No Matches",
                    systemImage: splitViewModel.searchQuery.isEmpty ? "tray" : "magnifyingglass",
                    description: Text(
                        splitViewModel.searchQuery.isEmpty
                            ? "Create an item or sync your vault."
                            : "Try a different search query."
                    )
                )
            } else {
                VaultItemList(store: store, splitViewModel: splitViewModel, displayed: displayed, menu: menu)
                    .focused($isListFocused)
                    .onChange(of: splitViewModel.presentation.showsDetails) { _, visible in
                        if !visible, !isSearchFocused, !isSidebarFocused { isListFocused = true }
                    }
            }

            Divider()

            VaultTrashStatus(menu: menu)
            if splitViewModel.selectedSection == .trash {
                EmptyTrashButton(menu: menu)
                    .padding(8)
                Divider()
            }

            if let error = menu.batchError {
                HStack(alignment: .top) {
                    Text(error)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { menuState.batchFailure = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .font(.callout)
                .padding(10)
            }

            syncStatusBar
        }
    }

    private var sortMenu: some View {
        Menu {
            VaultSortOptions(menu: menu)
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .help("Sort Items")
    }

    private var syncStatusBar: some View {
        HStack(spacing: 8) {
            if store.syncInProgress {
                ProgressView()
                    .controlSize(.small)
                Text("Syncing...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let progress = menuState.batchProgress, store.isCurrentSession(of: progress.version) {
                ProgressView()
                    .controlSize(.small)
                Text("Updating \(progress.index) of \(progress.total)…")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if let lastSync = store.lastSyncAt {
                Image(systemName: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Synced \(lastSync.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Not synced yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let notice = menuState.copyNotice {
                Text("Copied \(notice.field.label)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .task(id: notice.id) {
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled, menuState.copyNotice?.id == notice.id else { return }
                        menuState.copyNotice = nil
                    }
            } else if let errorMessage = splitViewModel.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder
    private var detailColumn: some View {
        if splitViewModel.selectedSection == .watchtower && splitViewModel.searchQuery.isEmpty {
            WatchtowerView(menu: menu)
        } else if case .multiple(let selection) = splitViewModel.listSelection {
            ContentUnavailableView(
                "\(selection.count) Items Selected",
                systemImage: "checklist",
                description: Text("Use the Item menu or right-click a selected item to manage the selection.")
            )
        } else if !menu.folderSelectionNeedsRepair, let item = menu.visibleDetail {
            ItemDetailView(
                store: store,
                splitViewModel: splitViewModel,
                item: item
            )
            .environment(\.vaultCopyContext, menu)
            .disabled(store.isDeletingTrash)
            .id(splitViewModel.detailRevealEpoch)
        } else {
            ContentUnavailableView(
                "Select an Item",
                systemImage: "key.viewfinder",
                description: Text("Choose an item from the list or press ⌘N to create a new entry.")
            )
        }
    }
}

private struct VaultFolderSheet: View {
    let menu: VaultMenuContext
    let form: VaultFolderForm
    @State private var name: String
    @FocusState private var focused: Bool

    init(menu: VaultMenuContext, form: VaultFolderForm) {
        self.menu = menu
        self.form = form
        _name = State(initialValue: form.initialName)
    }

    var body: some View {
        if menu.folderForm === form {
            VStack(alignment: .leading, spacing: 14) {
                Text(form.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                TextField("Folder name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                HStack {
                    Button("Cancel", role: .cancel) { menu.cancel(form) }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    if menu.state.writing { ProgressView().controlSize(.small) }
                    Button(form.command) { menu.submit(form, name: name) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(form.validName(name) == nil)
                }
            }
            .padding(20)
            .frame(width: 360)
            .disabled(menu.state.writing)
            .interactiveDismissDisabled(menu.state.writing)
            .background {
                VaultWindowMarker(marker: form.marker)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onAppear { focused = true }
        }
    }
}

struct ContentColumnPlaceholder: View {
    let title: String
    let systemImage: String
    let description: Text

    var body: some View {
        ContentUnavailableView {
            Label {
                NativeLabel(text: title, style: .title2, weight: .semibold, wraps: true)
            } icon: {
                Image(systemName: systemImage)
            }
        } description: {
            description
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct VaultItemGroup: Identifiable {
    let id: VaultSidebarSection?
    let title: String
    let items: [FfiVaultItem]

    static func grouped(_ items: [FfiVaultItem]) -> [Self] {
        let byType = Dictionary(grouping: items) { item -> VaultSidebarSection? in
            switch item.cipherType {
            case .login: item.isApiCredential ? .apiCredentials : .logins
            case .card: .cards
            case .identity: .identities
            case .secureNote: .secureNotes
            case .sshKey: .sshKeys
            case .other: nil
            }
        }
        var result: [Self] = []
        for category in VaultDestination.categories {
            if let rows = byType[category.id] {
                result.append(Self(id: category.id, title: category.title, items: rows))
            }
        }
        if let other = byType[nil] {
            result.append(Self(id: nil, title: "Other", items: other))
        }
        return result
    }
}

struct VaultItemList: View {
    let store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let displayed: [FfiVaultItem]
    var menu: VaultMenuContext? = nil

    var body: some View {
        let groups = splitViewModel.groupsByType ? VaultItemGroup.grouped(displayed) : nil
        Group {
            if let menu, menu.store === store, menu.model === splitViewModel {
                vaultList(menu, groups: groups)
            } else if menu == nil {
                if let groups {
                    List(selection: $splitViewModel.selectedItemId) {
                        groupedRows(groups, row: row)
                    }
                } else {
                    List(displayed, id: \.id, selection: $splitViewModel.selectedItemId) { row($0) }
                }
            }
        }
        .listStyle(.inset)
        .onChange(of: splitViewModel.listSelection) { _, _ in
            store.recordUserActivity()
        }
    }

    private func groupedRows<Row: View>(
        _ groups: [VaultItemGroup], row: @escaping (FfiVaultItem) -> Row
    ) -> some View {
        ForEach(groups) { group in
            NativeLabel(text: group.title, style: .subheadline, weight: .semibold, secondary: true)
                .padding(.vertical, 4)
                .accessibilityAddTraits(.isHeader)
                .selectionDisabled()
            ForEach(group.items, id: \.id, content: row)
        }
    }

    private func vaultList(_ menu: VaultMenuContext, groups: [VaultItemGroup]?) -> some View {
        let rows: [String?]
        if let groups {
            rows = groups.flatMap { group -> [String?] in [nil] + group.items.map(\.id) }
        } else {
            rows = displayed.map(\.id)
        }
        let viewport = splitViewModel.navigation.viewport
        let selection = menu.itemSelection(for: displayed)
        func markedRow(_ item: FfiVaultItem) -> some View {
            row(item)
                .background {
                    if menu.ownsSelection {
                        VaultScrollMarker(viewport: viewport, rows: rows)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        return Group {
            if let groups {
                List(selection: selection) {
                    groupedRows(groups, row: markedRow)
                }
            } else {
                List(displayed, id: \.id, selection: selection) { markedRow($0) }
            }
        }
        .id(splitViewModel.navigation.revision)
        .contextMenu(forSelectionType: String.self) { ids in
            if let batch = menu.batchTarget(for: ids) {
                VaultItemActions(menu: menu, target: nil, batch: batch, shortcuts: false)
            } else if let target = menu.rowTarget(for: ids) {
                VaultItemActions(menu: menu, target: target, batch: nil, shortcuts: false)
            }
        }
        .disabled(store.isDeletingTrash || (menu.state.writing && splitViewModel.listSelection.isMultiple))
        .onChange(of: splitViewModel.listSelection) { _, selection in
            if selection.isMultiple { menu.state.copyNotice = nil }
        }
    }

    private func row(_ item: FfiVaultItem) -> some View {
        VaultItemRow(store: store, item: item, compact: splitViewModel.usesCompactList)
            .tag(item.id)
    }
}

private struct VaultItemRow: View {
    let store: VaultStore
    let item: FfiVaultItem
    let compact: Bool

    var body: some View {
        HStack(spacing: 10) {
            VaultItemIcon(store: store, item: item, listSymbol: true)
                .frame(width: 24)
                .help(ApiCredentialPresentation.typeTitle(of: item))
                .accessibilityLabel(ApiCredentialPresentation.typeTitle(of: item))

            VaultRowLines(item: item, subtitle: subtitle) {
                NativeLabel(text: $0, weight: .medium)
            } caption: {
                NativeLabel(text: $0, style: .caption1, secondary: true)
            }

            Spacer()

            if hasTotp {
                Image(systemName: "clock.badge.checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("TOTP configured")
            }
        }
        .padding(.vertical, compact ? 1 : 4)
    }

    private var hasTotp: Bool {
        guard let totp = item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !totp.isEmpty
    }

    private var subtitle: String? {
        if VaultSplitViewModel.requiresReprompt(item), item.cipherType != .login {
            return nil
        }
        if item.cipherType == .secureNote {
            return store.publishedNoteSubtitle(for: item.id)
        }
        return VaultItemSubtitle.text(for: item)
    }
}
