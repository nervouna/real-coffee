import RealCoffeeKit
import SwiftUI
import UIKit

struct iOSVaultListView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    @Bindable var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @Binding var selectedTab: iOSTab

    private var activeFolderName: String {
        guard let folderId = splitViewModel.selectedFolderId,
              let folder = store.folders.first(where: { $0.id == folderId })
        else {
            return "All Folders"
        }
        return folder.name
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var filterBarSectionMargin: CGFloat?
    @State private var listAppearances = 0
    @State private var deletion = iOSListDeletion()
    @State private var environmentImport: iOSEnvironmentImport?
    @State private var variableSearch = iOSVariableSearch()
    @State private var showsSearch = false
    @State private var isDropTarget = false

    private var isActive: Bool {
        selectedTab == .vault && scenePhase == .active && !lifecycleCoordinator.isPrivacyCoverVisible
            && deletion.pending == nil
    }

    private var input: iOSVaultInput {
        iOSVaultInput(
            store: store, model: splitViewModel, compact: horizontalSizeClass != .regular, search: variableSearch
        )
    }

    private var currentImport: iOSEnvironmentImport? {
        guard let environmentImport, environmentImport.belongs(to: store, model: splitViewModel),
              environmentImport.isCurrent else { return nil }
        return environmentImport
    }

    private var editorPresentation: Binding<ItemEditorMode?> {
        guard iOSEnvironmentImport.isImport(splitViewModel.presentedEditorMode) else {
            return $splitViewModel.presentedEditorMode
        }
        return currentImport?.presentation ?? .constant(nil)
    }

    var body: some View {
        navigation
            .environment(\.variableSearch, variableSearch)
            .background {
                if let environmentImport {
                    iOSImportWindow(session: environmentImport)
                        .id(ObjectIdentifier(environmentImport))
                }
                if UIDevice.current.userInterfaceIdiom == .pad {
                    iOSVaultInteractions(
                        input: input,
                        isActive: { isActive },
                        present: { environmentImport = $0 },
                        showSearch: {
                            if horizontalSizeClass == .regular { columnVisibility = .all }
                            showsSearch = true
                        },
                        highlight: { if isDropTarget != $0 { isDropTarget = $0 } }
                    )
                }
            }
            .overlay {
                if isDropTarget, isActive, input.isAvailable {
                    Label("Drop one file to import .env", systemImage: "square.and.arrow.down")
                        .font(.headline)
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.accentColor.opacity(0.1))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16)
                                .strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        }
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .sheet(item: editorPresentation) { mode in
                Group {
                    if iOSEnvironmentImport.isImport(mode) {
                        if let currentImport, currentImport.mode.draft === mode.draft {
                            iOSEnvironmentImportSheet(session: currentImport, onSaved: selectSavedItem)
                        }
                    } else {
                        iOSItemEditorSheet(
                            store: store,
                            mode: mode,
                            initialFolderId: splitViewModel.selectedFolderId,
                            onSaved: selectSavedItem
                        )
                    }
                }
                .id(ObjectIdentifier(mode.draft))
            }
            .onChange(of: environmentImport != nil && currentImport == nil) { _, expired in
                guard expired else { return }
                environmentImport?.close()
                environmentImport = nil
            }
            .onChange(of: horizontalSizeClass) {
                guard selectedTab == .vault else { return }
                cancelPendingInput()
                if splitViewModel.presentedEditorMode == nil, let id = splitViewModel.openVaultItemId {
                    splitViewModel.hideItemDetail(id: id, store: store)
                }
            }
            .onChange(of: selectedTab) {
                if selectedTab != .vault { cancelPendingInput() }
            }
            .onChange(of: scenePhase) {
                if scenePhase == .background { cancelPendingInput() }
            }
            .onDisappear {
                isDropTarget = false
                environmentImport?.vaultDisappeared()
            }
    }

    private func cancelPendingInput() {
        isDropTarget = false
        environmentImport?.leaveVault()
    }

    private func selectSavedItem(_ saved: FfiVaultItem) {
        if horizontalSizeClass == .regular {
            splitViewModel.openVaultItemId = saved.id
        } else {
            splitViewModel.selectedItemId = saved.id
        }
    }

    @ViewBuilder
    private var navigation: some View {
        if horizontalSizeClass == .regular {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                vaultList(selection: $splitViewModel.openVaultItemId)
                    .navigationSplitViewColumnWidth(min: 360, ideal: 384, max: 480)
            } detail: {
                if let itemId = splitViewModel.openVaultItemId {
                    itemDetail(itemId: itemId)
                        .id(itemId)
                } else {
                    ContentUnavailableView("No Item Selected", systemImage: "lock.rectangle.stack")
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationStack(path: Binding(
                get: { splitViewModel.compactVaultPath },
                set: { splitViewModel.setCompactVaultPath($0, store: store) }
            )) {
                vaultList(selection: nil)
                    .navigationDestination(for: String.self) { itemId in
                        itemDetail(itemId: itemId)
                    }
            }
        }
    }

    private func itemDetail(itemId: String) -> some View {
        iOSItemDetailContainerView(
            store: store,
            splitViewModel: splitViewModel,
            clipboardBanner: clipboardBanner,
            itemId: itemId,
            showsVaultItem: true
        )
    }

    fileprivate static let listSpace = "vaultList"

    private func vaultList(selection: Binding<String?>?) -> some View {
        List(selection: selection) {
            Section {
                categoryFilterBar
                    .measuringSectionMargin($filterBarSectionMargin)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            .fullWidthSectionMargins(isActive: filterBarSectionMargin != nil)

            if let errorMessage = splitViewModel.errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            let displayed = splitViewModel.filteredItems(in: store)
            if displayed.isEmpty {
                Section {
                    ContentUnavailableView(
                        splitViewModel.searchQuery.isEmpty ? "No Items" : "No Matches",
                        systemImage: splitViewModel.searchQuery.isEmpty ? "tray" : "magnifyingglass",
                        description: Text(
                            splitViewModel.searchQuery.isEmpty
                                ? "Tap + to create an item or pull to sync."
                                : "Try a different search query or filter."
                        )
                    )
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(displayed, id: \.id) { item in
                        let version = store.itemVersion(for: item.id)
                        NavigationLink(value: item.id) {
                            iOSVaultItemRow(store: store, item: item)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if let version {
                                trailingSwipeActions(for: item, version: version)
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if let version {
                                leadingSwipeActions(for: item, version: version)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("\(displayed.count) \(displayed.count == 1 ? "item" : "items")")
                        Spacer()
                        if let lastSync = store.lastSyncAt {
                            Text("Synced \(lastSync.formatted(date: .omitted, time: .shortened))")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .onAppear { listAppearances += 1 }
        .coordinateSpace(.named(Self.listSpace))
        .resettingSectionMargin($filterBarSectionMargin)
        .moveToTrashConfirmation(splitViewModel, store: store, origin: .list)
        .modifier(PermanentDeletionDialog(deletion: deletion, store: store, splitViewModel: splitViewModel))
        .navigationTitle("Vault")
        .searchable(text: $splitViewModel.searchQuery, isPresented: $showsSearch, prompt: "Search vault")
        .refreshable {
            await splitViewModel.sync(store: store)
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarLeading) {
                folderFilterMenu

                Button {
                    Task {
                        try? await store.lock()
                    }
                } label: {
                    Image(systemName: "lock")
                        .environment(\.symbolVariants, .none)
                }
                .accessibilityLabel("Lock Vault")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                sortMenu
                addMenu
            }
        }
        .alert("New Folder", isPresented: $splitViewModel.isNewFolderSheetPresented) {
            TextField("Folder name", text: $splitViewModel.newFolderName)
            Button("Cancel", role: .cancel) {
                splitViewModel.newFolderName = ""
            }
            Button("Create") {
                let targetName = splitViewModel.newFolderName
                Task {
                    splitViewModel.newFolderName = targetName
                    await splitViewModel.createFolder(store: store)
                    if case .folder(let id) = splitViewModel.selectedSection {
                        splitViewModel.selectedFolderId = id
                        splitViewModel.selectedSection = .allItems
                    }
                }
            }
        }
    }

    private var visibleChips: [iOSCategoryChip] {
        iOSVaultCategories.chips.filter { splitViewModel.isSidebarSectionVisible($0.section, in: store) }
    }

    private var categoryFilterBar: some View {
        ScrollViewReader { proxy in
            categoryChipScroller
                .onAppear { revealSelectedChip(proxy) }
                .onChange(of: splitViewModel.selectedSection) { _, _ in
                    revealSelectedChip(proxy)
                }
                .onChange(of: listAppearances) { _, _ in
                    revealSelectedChip(proxy)
                }
                .onChange(of: splitViewModel.compactVaultPath.isEmpty) { _, isEmpty in
                    if isEmpty { revealSelectedChip(proxy) }
                }
        }
    }

    private func revealSelectedChip(_ proxy: ScrollViewProxy) {
        let selected = splitViewModel.selectedSection
        guard visibleChips.contains(where: { $0.section == selected }) else { return }
        Task { @MainActor in
            withAnimation {
                proxy.scrollTo(selected, anchor: .center)
            }
            #if DEBUG
            iOSFilterMotion.fixture?.revealed()
            #endif
        }
    }

    private var categoryChipScroller: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(visibleChips) { chip in
                    let isSelected = splitViewModel.selectedSection == chip.section
                    let count = splitViewModel.count(for: chip.section, in: store)
                    Button {
                        splitViewModel.selectedSection = chip.section
                        store.recordUserActivity()
                    } label: {
                        Label {
                            HStack(spacing: 4) {
                                Text(chip.title)
                                if count > 0 {
                                    Text("\(count)")
                                        .monospacedDigit()
                                        .opacity(0.7)
                                }
                            }
                        } icon: {
                            Image(systemName: chip.systemImage)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .id(chip.section)
                }
            }
            .contentShape(.interaction, Rectangle())
            .padding(.horizontal, 16)
            #if DEBUG
            .background {
                if let pan = iOSFilterMotion.fixture?.pan,
                   let anchor = iOSFilterPanAnchor(observation: pan, sectionMargin: filterBarSectionMargin) {
                    anchor.allowsHitTesting(false)
                }
            }
            #endif
        }
        .contentMargins(.horizontal, filterBarSectionMargin ?? 0, for: .scrollContent)
        .accessibilityIdentifier("categoryFilterBar")
        #if DEBUG
        .modifier(iOSFilterMotionObservation())
        #endif
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort By", selection: $splitViewModel.sortKeySelection) {
                Text("Most Used").tag(VaultItemSort.Key.mostUsed)
                Text("Name").tag(VaultItemSort.Key.name)
                Text("Date Modified").tag(VaultItemSort.Key.modified)
                Text("Date Created").tag(VaultItemSort.Key.created)
            }
            .pickerStyle(.inline)
            Divider()
            Picker("Order", selection: $splitViewModel.itemListSort.ascending) {
                Text("Ascending").tag(true)
                Text("Descending").tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort", systemImage: "line.3.horizontal.decrease")
                .labelStyle(.iconOnly)
        }
    }

    private var folderFilterMenu: some View {
        Menu {
            Button {
                splitViewModel.selectedFolderId = nil
                store.recordUserActivity()
            } label: {
                if splitViewModel.selectedFolderId == nil {
                    Label("All Folders", systemImage: "checkmark")
                } else {
                    Text("All Folders")
                }
            }

            if !store.folders.isEmpty {
                Divider()
                ForEach(store.folders, id: \.id) { folder in
                    Button {
                        splitViewModel.selectedFolderId = folder.id
                        store.recordUserActivity()
                    } label: {
                        if splitViewModel.selectedFolderId == folder.id {
                            Label(folder.name, systemImage: "checkmark")
                        } else {
                            Label(folder.name, systemImage: "folder")
                        }
                    }
                }
            }

            Divider()
            Button {
                splitViewModel.newFolderName = ""
                splitViewModel.isNewFolderSheetPresented = true
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
        } label: {
            Label(activeFolderName, systemImage: "folder")
                .labelStyle(.iconOnly)
                .environment(\.symbolVariants, .none)
        }
    }

    private var addMenu: some View {
        let target = input
        return Menu {
            Button {
                splitViewModel.presentedEditorMode = .create(.login)
            } label: {
                Label("New Login", systemImage: "person.badge.key")
            }
            Button {
                splitViewModel.presentedEditorMode = .createApiCredential
            } label: {
                Label("New API Credential", systemImage: "key.horizontal")
            }
            Button {
                splitViewModel.presentedEditorMode = .create(.card)
            } label: {
                Label("New Card", systemImage: "creditcard")
            }
            Button {
                splitViewModel.presentedEditorMode = .create(.identity)
            } label: {
                Label("New Identity", systemImage: "person.text.rectangle")
            }
            Button {
                splitViewModel.presentedEditorMode = .create(.secureNote)
            } label: {
                Label("New Secure Note", systemImage: "note.text")
            }
            Button {
                splitViewModel.presentedEditorMode = .create(.sshKey)
            } label: {
                Label("New SSH Key", systemImage: "terminal")
            }
            Divider()
            Button {
                guard isActive, let session = target.beginImport() else { return }
                environmentImport = session
            } label: {
                Label("Import .env", systemImage: "square.and.arrow.down")
            }
            .disabled(!isActive || !target.isAvailable)
            Divider()
            Button {
                splitViewModel.newFolderName = ""
                splitViewModel.isNewFolderSheetPresented = true
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("New Item")
    }

    @ViewBuilder
    private func trailingSwipeActions(for item: FfiVaultItem, version: VaultStore.ItemVersion) -> some View {
        if item.deletedDate != nil {
            let generation = store.confirmedTrashGeneration(for: version)
            Button("Delete") {
                guard let generation, store.confirmedTrashGeneration(for: version) == generation else { return }
                deletion.stage(item, in: store)
            }
            .disabled(generation == nil)
            .tint(.red)
            Button("Restore") {
                Task {
                    guard let current = currentItem(for: version) else { return }
                    await splitViewModel.restore(id: current.id, store: store)
                }
            }
            .tint(.blue)
        } else {
            Button {
                guard let current = currentItem(for: version) else { return }
                splitViewModel.requestTrash(current, from: .list, store: store)
            } label: {
                Label("Trash", systemImage: "trash")
            }
            .tint(.red)

            if iOSVaultRowAppearance.quickSecret(for: item) != nil {
                Button {
                    guard let current = currentItem(for: version),
                          let secret = iOSVaultRowAppearance.quickSecret(for: current)
                    else { return }
                    clipboardBanner.copySensitive(
                        secret.value,
                        label: secret.label,
                        forItemId: current.id,
                        store: store
                    )
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .tint(.accentColor)
            }
        }
    }

    @ViewBuilder
    private func leadingSwipeActions(for item: FfiVaultItem, version: VaultStore.ItemVersion) -> some View {
        if item.deletedDate == nil {
            Button {
                Task {
                    guard let current = currentItem(for: version) else { return }
                    await splitViewModel.toggleFavorite(current, store: store)
                }
            } label: {
                Label(
                    item.favorite ? "Unfavorite" : "Favorite",
                    systemImage: item.favorite ? "star.slash" : "star.fill"
                )
            }
            .tint(.yellow)

            if item.login?.username?.isEmpty == false {
                Button {
                    guard let current = currentItem(for: version),
                          let username = current.login?.username, !username.isEmpty
                    else { return }
                    clipboardBanner.copySensitive(
                        username,
                        label: "Username",
                        forItemId: current.id,
                        store: store
                    )
                } label: {
                    Label("User", systemImage: "person.crop.circle")
                }
                .tint(.indigo)
            }
        }
    }

    private func currentItem(for version: VaultStore.ItemVersion) -> FfiVaultItem? {
        guard store.itemVersion(for: version.itemId) == version else { return nil }
        return store.publishedItem(for: version.itemId)
    }
}

private struct iOSVaultItemRow: View {
    let store: VaultStore
    let item: FfiVaultItem

    var body: some View {
        HStack(spacing: 12) {
            iOSVaultItemIcon(store: store, item: item)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(iOSVaultRowAppearance.typeLabel(of: item))

            VaultRowLabel(item: item, subtitle: subtitle, subtitleStyle: .secondary)
                .font(.body)

            Spacer()

            if hasTotp {
                Image(systemName: "clock.badge.checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var hasTotp: Bool {
        guard let totp = item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !totp.isEmpty
    }

    private var subtitle: String? {
        iOSVaultRowAppearance.subtitle(of: item)
    }
}

private extension View {
    @ViewBuilder
    func fullWidthSectionMargins(isActive: Bool) -> some View {
        if #available(iOS 26.0, *), isActive {
            self.listSectionMargins(.horizontal, 0)
        } else {
            self
        }
    }

    @ViewBuilder
    func measuringSectionMargin(_ margin: Binding<CGFloat?>) -> some View {
        if #available(iOS 26.0, *) {
            self.onGeometryChange(for: CGFloat.self) {
                $0.frame(in: .named(iOSVaultListView.listSpace)).minX
            } action: { leading in
                if margin.wrappedValue == nil {
                    margin.wrappedValue = leading
                }
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func resettingSectionMargin(_ margin: Binding<CGFloat?>) -> some View {
        if #available(iOS 26.0, *) {
            self.onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: { _ in
                margin.wrappedValue = nil
            }
        } else {
            self
        }
    }
}
