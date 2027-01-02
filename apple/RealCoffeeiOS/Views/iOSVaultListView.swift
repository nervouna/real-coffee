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
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var filterMeasurements = iOSFilterBarMeasurements()
    @State private var listAppearances = 0
    @State private var deletion = iOSListDeletion()
    @State private var environmentImport: iOSEnvironmentImport?
    @State private var variableSearch = iOSVariableSearch()
    @State private var showsSearch = false
    @State private var isDropTarget = false

    private var filterBar: iOSFilterBarLayout { filterMeasurements.layout }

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
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: iOSLayout.panelRadius))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.accentColor.opacity(0.1))
                        .overlay {
                            RoundedRectangle(cornerRadius: iOSLayout.panelRadius)
                                .strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        }
                        .padding(iOSLayout.controlGap)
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
            .onChange(of: splitViewModel.visibleVaultItemId, initial: true) {
                splitViewModel.closeExpiredVaultItem(store: store)
            }
            .onChange(of: layoutDirection) {
                filterMeasurements.update {
                    $0.invalidateIfNeeded(sizeClass: horizontalSizeClass, direction: layoutDirection)
                }
            }
            .onChange(of: horizontalSizeClass) {
                filterMeasurements.update {
                    $0.invalidateIfNeeded(sizeClass: horizontalSizeClass, direction: layoutDirection)
                }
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
        splitViewModel.selectSavedVaultItem(saved, compact: horizontalSizeClass != .regular, store: store)
    }

    @ViewBuilder
    private var navigation: some View {
        let displayed = splitViewModel.filteredItems(in: store)
        let list = iOSVaultNavigation(store: store, model: splitViewModel, displayed: displayed)
        if horizontalSizeClass == .regular {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                vaultList(displayed, navigation: list)
                    .navigationSplitViewColumnWidth(min: 360, ideal: 384, max: 480)
            } detail: {
                if let itemId = splitViewModel.visibleVaultItemId {
                    itemDetail(itemId: itemId)
                        .id(itemId)
                } else {
                    ContentUnavailableView("No Item Selected", systemImage: "lock.rectangle.stack")
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationStack(path: list.compactPath) {
                vaultList(displayed, navigation: list)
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

    private func vaultList(_ displayed: [FfiVaultItem], navigation: iOSVaultNavigation) -> some View {
        let selection = horizontalSizeClass == .regular ? navigation.selection : nil
        return List(selection: selection) {
            Section {
                categoryFilterBar
                    .listRowInsets(EdgeInsets(
                        top: iOSLayout.chipRowInset, leading: 0, bottom: iOSLayout.chipRowInset, trailing: 0
                    ))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            .fullWidthSectionMargins(isActive: filterBar.expanded)

            if let errorMessage = splitViewModel.errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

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
                        let row = iOSVaultRowAppearance(item: item, store: store)
                        NavigationLink(value: item.id) {
                            iOSVaultItemRow(store: store, item: item, appearance: row)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if let version = row.version {
                                trailingSwipeActions(
                                    for: item, version: version, offersCopy: row.offersCopy, navigation: navigation
                                )
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if let version = row.version {
                                leadingSwipeActions(for: item, version: version, navigation: navigation)
                            }
                        }
                    }
                } header: {
                    HStack {
                        VaultItemCount(count: displayed.count)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer()
                        if let lastSync = store.lastSyncAt {
                            Text("Synced \(lastSync.formatted(date: .omitted, time: .shortened))")
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
            }
        }
        .listStyle(.insetGrouped)
        .onAppear { listAppearances += 1 }
        .coordinateSpace(.named(Self.listSpace))
        .onGeometryChange(for: iOSFilterBarLayout.Column.self) { [layoutDirection, horizontalSizeClass] proxy in
            iOSFilterBarLayout.Column(
                width: proxy.size.width, leading: proxy.safeAreaInsets.leading, trailing: proxy.safeAreaInsets.trailing,
                direction: layoutDirection, sizeClass: horizontalSizeClass
            )
        } action: { column in
            filterMeasurements.update { $0.updateColumn(column) }
        }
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
                        if splitViewModel.selectedItemId == nil { splitViewModel.closeVaultItem(store: store) }
                        splitViewModel.selectVaultFolder(id, store: store)
                        splitViewModel.selectVaultSection(.allItems, store: store)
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
                .onChange(of: filterBar, initial: true) { _, _ in
                    revealSelectedChip(proxy)
                }
                .onChange(of: splitViewModel.selectedSection) { _, _ in
                    revealSelectedChip(proxy, animation: .default)
                }
                .onChange(of: listAppearances) { _, _ in
                    revealSelectedChip(proxy)
                }
                .onChange(of: splitViewModel.compactVaultPath.isEmpty) { _, isEmpty in
                    if isEmpty { revealSelectedChip(proxy) }
                }
        }
    }

    private func revealSelectedChip(_ proxy: ScrollViewProxy, animation: Animation? = nil) {
        let measured = filterBar
        if #available(iOS 26.0, *), measured.viewport == nil || measured.nativeColumn == nil { return }
        let selected = splitViewModel.selectedSection
        guard visibleChips.contains(where: { $0.section == selected }) else { return }
        Task { @MainActor in
            guard splitViewModel.selectedSection == selected, filterBar == measured else { return }
            withAnimation(animation) {
                proxy.scrollTo(selected, anchor: .center)
            }
            #if DEBUG
            iOSFilterMotion.fixture?.revealed()
            #endif
        }
    }

    private var categoryChipScroller: some View {
        let margins = filterBar.margins
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: iOSLayout.controlGap) {
                ForEach(visibleChips) { chip in
                    let isSelected = splitViewModel.selectedSection == chip.section
                    let count = splitViewModel.count(for: chip.section, in: store)
                    Button {
                        splitViewModel.selectVaultSection(chip.section, store: store)
                        store.recordUserActivity()
                    } label: {
                        Label {
                            HStack(spacing: iOSLayout.labelGap) {
                                Text(chip.title)
                                if count > 0 {
                                    Text("\(count)")
                                        .monospacedDigit()
                                        .opacity(0.7)
                                }
                            }
                        } icon: {
                            iOSVaultIcon(systemImage: chip.systemImage)
                        }
                        .font(iOSLayout.chipFont)
                        .padding(.horizontal, iOSLayout.controlInset)
                        .padding(.vertical, iOSLayout.chipVerticalInset)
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
            .padding(.horizontal, iOSLayout.contentInset)
            .padding(margins ?? EdgeInsets())
            .background {
                if #available(iOS 26.0, *), let column = filterBar.column,
                   let viewport = filterBar.viewport, viewport.size.width > 0 {
                    iOSFilterSectionProbe(
                        column: column, viewport: viewport, appliedMargins: filterBar.scrollMargins,
                        measurements: filterMeasurements
                    )
                    .containerRelativeFrame(.horizontal)
                    .allowsHitTesting(false)
                }
            }
            #if DEBUG
            .background {
                if let pan = iOSFilterMotion.fixture?.pan,
                   let anchor = iOSFilterPanAnchor(observation: pan, sectionMargin: filterBar.nativeCardMargins?.leading) {
                    anchor.allowsHitTesting(false)
                }
            }
            #endif
        }
        .contentMargins(.horizontal, filterBar.scrollMargins, for: .scrollContent)
        .filterResizeAnchor(for: splitViewModel.selectedSection)
        .measuringFilterInsets(filterMeasurements)
        .accessibilityIdentifier("categoryFilterBar")
        #if DEBUG
        .modifier(iOSFilterMotionObservation())
        #endif
        .measuringFilterBar(filterMeasurements)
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
                splitViewModel.selectVaultFolder(nil, store: store)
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
                        splitViewModel.selectVaultFolder(folder.id, store: store)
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
    private func trailingSwipeActions(
        for item: FfiVaultItem, version: VaultStore.ItemVersion, offersCopy: Bool, navigation: iOSVaultNavigation
    ) -> some View {
        if item.deletedDate != nil {
            let generation = store.confirmedTrashGeneration(for: version)
            Button("Delete") {
                guard let generation, store.confirmedTrashGeneration(for: version) == generation,
                      navigation.currentItem(for: version) != nil else { return }
                deletion.stage(item, in: store)
            }
            .disabled(generation == nil)
            .tint(.red)
            Button("Restore") {
                Task {
                    guard let current = navigation.currentItem(for: version) else { return }
                    await splitViewModel.restore(id: current.id, store: store)
                }
            }
            .tint(.blue)
        } else {
            Button {
                guard let current = navigation.currentItem(for: version) else { return }
                splitViewModel.requestTrash(current, from: .list, store: store)
            } label: {
                Label("Trash", systemImage: "trash")
            }
            .tint(.red)

            if offersCopy {
                Button {
                    guard let current = navigation.currentItem(for: version),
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
    private func leadingSwipeActions(
        for item: FfiVaultItem, version: VaultStore.ItemVersion, navigation: iOSVaultNavigation
    ) -> some View {
        if item.deletedDate == nil {
            Button {
                Task {
                    guard let current = navigation.currentItem(for: version) else { return }
                    await splitViewModel.toggleFavorite(current, store: store)
                }
            } label: {
                Label(
                    item.favorite ? "Unfavorite" : "Favorite",
                    systemImage: item.favorite ? "star.slash" : "star.fill"
                )
            }
            .tint(.yellow)

            if item.cipherType == .login, item.login?.username?.isEmpty == false {
                Button {
                    guard let current = navigation.currentItem(for: version),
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
}

private struct VaultItemCount: UIViewRepresentable {
    let count: Int

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.isAccessibilityElement = true
        label.accessibilityIdentifier = "vaultItemCount"
        label.accessibilityTraits = [.staticText, .header]
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        label.text = "\(count.formatted()) \(count == 1 ? "item" : "items")"
    }
}

private struct iOSVaultIcon: View {
    let systemImage: String

    var body: some View {
        if systemImage == iOSVaultCategories.environmentSymbol {
            Image(systemName: "doc")
                .overlay {
                    Image(systemName: systemImage)
                        .resizable()
                        .scaledToFit()
                        .padding(.horizontal, iOSLayout.symbolInset)
                        .offset(y: iOSLayout.symbolInset)
                        .accessibilityHidden(true)
                }
        } else {
            Image(systemName: systemImage)
        }
    }
}

private struct iOSVaultItemRow: View {
    let store: VaultStore
    let item: FfiVaultItem
    let appearance: iOSVaultRowAppearance

    var body: some View {
        HStack(spacing: iOSLayout.controlInset) {
            icon
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: iOSLayout.listIconWidth)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(iOSVaultRowAppearance.typeLabel(of: item))

            VaultRowLabel(item: item, subtitle: appearance.subtitle, subtitleStyle: .secondary)
                .font(.body)

            Spacer()

            if hasTotp {
                Image(systemName: "clock.badge.checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, iOSLayout.textGap)
    }

    private var hasTotp: Bool {
        guard let totp = item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !totp.isEmpty
    }

    @ViewBuilder
    private var icon: some View {
        if appearance.systemImage == iOSVaultCategories.environmentSymbol {
            iOSVaultIcon(systemImage: appearance.systemImage)
        } else {
            iOSVaultItemIcon(store: store, item: item)
        }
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
    func measuringFilterBar(_ measurements: iOSFilterBarMeasurements) -> some View {
        if #available(iOS 26.0, *), let column = measurements.layout.column {
            let expanded = measurements.layout.expanded
            self.onGeometryChange(for: iOSFilterBarLayout.Measurement.self) { proxy in
                let frame = proxy.frame(in: .named(iOSVaultListView.listSpace))
                let bounds = CGRect(x: frame.minX, y: 0, width: frame.width, height: 0)
                return iOSFilterBarLayout.Measurement(column: column, expanded: expanded, bounds: bounds)
            } action: { sample in
                measurements.update { $0.measure(sample) }
            }
            .padding(measurements.layout.sectionPadding)
        } else {
            self
        }
    }

    @ViewBuilder
    func filterResizeAnchor(for section: VaultSidebarSection) -> some View {
        if #available(iOS 26.0, *) {
            let anchor: UnitPoint? = switch section {
            case .allItems: .leading
            case .trash: .trailing
            default: nil
            }
            self.defaultScrollAnchor(anchor, for: .sizeChanges)
        } else {
            self
        }
    }

    @ViewBuilder
    func measuringFilterInsets(_ measurements: iOSFilterBarMeasurements) -> some View {
        if #available(iOS 26.0, *), let column = measurements.layout.column, measurements.layout.expanded {
            self.onScrollGeometryChange(for: EdgeInsets.self) { geometry in
                let insets = geometry.contentInsets
                return EdgeInsets(top: 0, leading: insets.leading, bottom: 0, trailing: insets.trailing)
            } action: { _, insets in
                measurements.update { $0.setContentInsets(insets, in: column) }
            }
        } else {
            self
        }
    }
}
