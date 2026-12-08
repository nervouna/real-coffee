import RealCoffeeKit
import SwiftUI

struct MainVaultView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        NavigationSplitView {
            sidebar
        } content: {
            contentColumn
        } detail: {
            detailColumn
        }
        .onChange(of: splitViewModel.searchFocusRequestToken) { _, _ in
            isSearchFocused = true
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button {
                        splitViewModel.presentedEditorMode = .create(.login)
                    } label: {
                        Label("Login", systemImage: "person.badge.key")
                    }
                    Button {
                        splitViewModel.isNewApiKeySheetPresented = true
                    } label: {
                        Label("API Key", systemImage: "key.horizontal")
                    }
                    Button {
                        splitViewModel.presentedEditorMode = .create(.card)
                    } label: {
                        Label("Card", systemImage: "creditcard")
                    }
                    Button {
                        splitViewModel.presentedEditorMode = .create(.identity)
                    } label: {
                        Label("Identity", systemImage: "person.text.rectangle")
                    }
                    Button {
                        splitViewModel.presentedEditorMode = .create(.secureNote)
                    } label: {
                        Label("Secure Note", systemImage: "note.text")
                    }
                } label: {
                    Label("New Item", systemImage: "plus")
                }

                Button {
                    splitViewModel.isGeneratorPresented = true
                } label: {
                    Label("Generator", systemImage: "wand.and.stars")
                }
                .help("Open Password & Passphrase Generator")

                Button {
                    Task {
                        await splitViewModel.sync(store: store)
                    }
                } label: {
                    Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(store.syncInProgress)
                .help("Sync Vault")

                Button {
                    Task {
                        try? await store.lock()
                    }
                } label: {
                    Label("Lock", systemImage: "lock.fill")
                }
                .help("Lock Vault")
            }
        }
        .sheet(isPresented: $splitViewModel.isNewFolderSheetPresented) {
            newFolderSheet
        }
        .sheet(isPresented: $splitViewModel.isGeneratorPresented) {
            GeneratorView(store: store)
        }
        .sheet(isPresented: $splitViewModel.isNewApiKeySheetPresented) {
            ApiKeyEditorSheet(
                store: store,
                initialFolderId: activeFolderId
            ) { created in
                splitViewModel.selectedItemId = created.id
            }
        }
        .sheet(item: $splitViewModel.presentedEditorMode) { mode in
            ItemEditorSheet(
                store: store,
                mode: mode,
                initialFolderId: activeFolderId
            ) { saved in
                splitViewModel.selectedItemId = saved.id
            }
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
                sidebarRow(.allItems, title: "All Items", systemImage: "tray.full")
                sidebarRow(.favorites, title: "Favorites", systemImage: "star")
                sidebarRow(.logins, title: "Logins", systemImage: "person.badge.key")
                sidebarRow(.apiKeys, title: "API Keys", systemImage: "key.horizontal")
                sidebarRow(.cards, title: "Cards", systemImage: "creditcard")
                sidebarRow(.identities, title: "Identities", systemImage: "person.text.rectangle")
                sidebarRow(.secureNotes, title: "Secure Notes", systemImage: "note.text")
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
                        splitViewModel.newFolderName = ""
                        splitViewModel.isNewFolderSheetPresented = true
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
        return Label {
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
        .tag(section)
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
                List(displayed, id: \.id, selection: $splitViewModel.selectedItemId) { item in
                    VaultItemRow(
                        item: item,
                        isApiKey: store.isApiKeyNote(item),
                        maskedApiKeyPreview: store.extractApiKeyNote(item)?.fields.first(where: \.isSecret)?.maskedValue
                    )
                    .tag(item.id)
                }
                .listStyle(.inset)
                .onChange(of: splitViewModel.selectedItemId) { _, _ in
                    store.recordUserActivity()
                }
            }

            Divider()

            syncStatusBar
        }
        .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 380)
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

            if let errorMessage = splitViewModel.errorMessage {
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

private struct VaultItemRow: View {
    let item: FfiVaultItem
    let isApiKey: Bool
    let maskedApiKeyPreview: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(item.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if item.favorite {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                    }
                }

                if let subtitle = subtitleText {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if hasTotp {
                Image(systemName: "clock.badge.checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("TOTP configured")
            } else if isApiKey {
                Text("API")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.tint)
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

    private var iconName: String {
        if isApiKey {
            return "key.horizontal.fill"
        }
        switch item.cipherType {
        case .login: return "person.badge.key.fill"
        case .secureNote: return "note.text"
        case .card: return "creditcard.fill"
        case .identity: return "person.text.rectangle.fill"
        case .sshKey: return "terminal.fill"
        case .other: return "doc.fill"
        }
    }

    private var subtitleText: String? {
        if VaultSplitViewModel.requiresReprompt(item), item.cipherType != .login || isApiKey {
            return nil
        }
        if isApiKey {
            return maskedApiKeyPreview ?? "API Credential"
        }
        switch item.cipherType {
        case .login:
            if let user = item.login?.username, !user.isEmpty {
                return user
            }
            return item.login?.uris.first?.uri
        case .card:
            let brand = item.card?.brand ?? "Card"
            if let number = item.card?.number, number.count >= 4 {
                return "\(brand) •••• \(number.suffix(4))"
            }
            return brand
        case .identity:
            let fullName = [item.identity?.firstName, item.identity?.lastName]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return fullName.isEmpty ? item.identity?.email : fullName
        case .secureNote:
            return item.notes?.split(separator: "\n").first.map(String.init)
        case .sshKey, .other:
            return nil
        }
    }
}
