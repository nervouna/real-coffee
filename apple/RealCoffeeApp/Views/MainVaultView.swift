import RealCoffeeKit
import SwiftUI
import UniformTypeIdentifiers

struct MainVaultView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Environment(\.openURL) private var openURL
    @FocusState private var isSearchFocused: Bool
    @State private var menuState = VaultMenuState()
    @State private var editor: ItemEditorSession?

    private struct EditorIdentity: Equatable {
        let store: ObjectIdentifier
        let model: ObjectIdentifier
        let draft: ObjectIdentifier
        let session: UInt64
    }

    private var editorIdentity: EditorIdentity? {
        guard let mode = splitViewModel.presentedEditorMode else { return nil }
        return EditorIdentity(
            store: ObjectIdentifier(store), model: ObjectIdentifier(splitViewModel),
            draft: ObjectIdentifier(mode.draft), session: store.sessionEpoch
        )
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
        NavigationSplitView {
            sidebar
        } content: {
            contentColumn
        } detail: {
            detailColumn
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
        .onDisappear { menuState.marker.importer?.invalidate() }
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
                .disabled(store.syncInProgress)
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
        .sheet(isPresented: $splitViewModel.isNewFolderSheetPresented) {
            newFolderSheet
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

    private var activeFolderId: String? {
        if case .folder(let id) = splitViewModel.selectedSection {
            return id
        }
        return nil
    }

    private var sidebar: some View {
        List(selection: $splitViewModel.selectedSection) {
            Section("Vault") {
                ForEach(VaultDestination.categories) { destination in
                    sidebarRow(destination.id, title: destination.title, systemImage: destination.symbol)
                }
            }

            Section("Security") {
                sidebarRow(.watchtower, title: "Watchtower", systemImage: "shield.lefthalf.filled")
            }

            Section {
                ForEach(store.folders, id: \.id) { folder in
                    sidebarRow(.folder(id: folder.id), title: folder.name, systemImage: "folder")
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
                    .help("Create Folder")
                }
            }

            Section {
                sidebarRow(.trash, title: "Trash", systemImage: "trash")
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
    }

    private func sidebarRow(
        _ section: VaultSidebarSection,
        title: String,
        systemImage: String
    ) -> some View {
        let count = splitViewModel.count(for: section, in: store)
        return Group {
            if splitViewModel.isSidebarSectionVisible(section, in: store) {
                sidebarLabel(title: title, systemImage: systemImage, count: count)
                    .tag(section)
            }
        }
    }

    private func sidebarLabel(title: String, systemImage: String, count: Int) -> some View {
        Label {
            HStack {
                Text(title)
                Spacer()
                if count > 0 {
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
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search vault", text: $splitViewModel.searchQuery)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                if !splitViewModel.searchQuery.isEmpty {
                    Button {
                        splitViewModel.searchQuery = ""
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
                ContentColumnPlaceholder(
                    title: "Watchtower Audit",
                    systemImage: "shield.checkerboard",
                    description: Text("Inspect findings in the detail pane and click any login to jump to it.")
                )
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
            }

            Divider()

            syncStatusBar
        }
        .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 380)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                sortMenu
            }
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
            WatchtowerView(store: store, splitViewModel: splitViewModel)
        } else if let item = splitViewModel.selectedItem(in: store) {
            ItemDetailView(
                store: store,
                splitViewModel: splitViewModel,
                item: item
            )
            .environment(\.vaultCopyContext, menu)
            .id(splitViewModel.detailRevealEpoch)
        } else {
            ContentUnavailableView(
                "Select an Item",
                systemImage: "key.viewfinder",
                description: Text("Choose an item from the list or press ⌘N to create a new entry.")
            )
        }
    }

    private var newFolderSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Folder")
                .font(.title3.weight(.semibold))
            TextField("Folder name", text: $splitViewModel.newFolderName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Cancel", role: .cancel) {
                    splitViewModel.isNewFolderSheetPresented = false
                }
                Spacer()
                Button("Create") {
                    Task {
                        await splitViewModel.createFolder(store: store)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
    }
}

struct ContentColumnPlaceholder: View {
    let title: String
    let systemImage: String
    let description: Text

    var body: some View {
        ContentUnavailableView(title, systemImage: systemImage, description: description)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct VaultItemList: View {
    let store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let displayed: [FfiVaultItem]
    var menu: VaultMenuContext? = nil

    var body: some View {
        List(displayed, id: \.id, selection: $splitViewModel.selectedItemId) { item in
            VaultItemRow(store: store, item: item)
                .tag(item.id)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let menu, menu.store === store, menu.model === splitViewModel,
               let target = menu.rowTarget(for: ids) {
                VaultItemActions(menu: menu, target: target, shortcuts: false)
            }
        }
        .listStyle(.inset)
        .onChange(of: splitViewModel.selectedItemId) { _, _ in
            store.recordUserActivity()
        }
    }
}

private struct VaultItemRow: View {
    let store: VaultStore
    let item: FfiVaultItem

    var body: some View {
        HStack(spacing: 10) {
            VaultItemIcon(store: store, item: item)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 24)
                .help(ApiCredentialPresentation.typeTitle(of: item))
                .accessibilityLabel(ApiCredentialPresentation.typeTitle(of: item))

            VaultRowLabel(item: item, subtitle: subtitle, subtitleStyle: .secondary)

            Spacer()

            if hasTotp {
                Image(systemName: "clock.badge.checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("TOTP configured")
            }
        }
        .padding(.vertical, 4)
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
