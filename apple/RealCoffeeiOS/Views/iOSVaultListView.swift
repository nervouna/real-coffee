import RealCoffeeKit
import SwiftUI

private struct iOSCategoryChip: Identifiable {
    let section: VaultSidebarSection
    let title: String
    let systemImage: String

    var id: VaultSidebarSection { section }
}

struct iOSVaultListView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController

    private static let categoryChips: [iOSCategoryChip] = [
        iOSCategoryChip(section: .allItems, title: "All", systemImage: "tray.full"),
        iOSCategoryChip(section: .favorites, title: "Favorites", systemImage: "star"),
        iOSCategoryChip(section: .logins, title: "Logins", systemImage: "person.badge.key"),
        iOSCategoryChip(section: .apiKeys, title: "API Keys", systemImage: "key.horizontal"),
        iOSCategoryChip(section: .secureNotes, title: "Notes", systemImage: "note.text"),
        iOSCategoryChip(section: .cards, title: "Cards", systemImage: "creditcard"),
        iOSCategoryChip(section: .identities, title: "Identities", systemImage: "person.text.rectangle"),
        iOSCategoryChip(section: .trash, title: "Trash", systemImage: "trash"),
    ]

    private var activeFolderName: String {
        guard let folderId = splitViewModel.selectedFolderId,
              let folder = store.folders.first(where: { $0.id == folderId })
        else {
            return "All Folders"
        }
        return folder.name
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    categoryFilterBar
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                }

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
                            NavigationLink(value: item.id) {
                                iOSVaultItemRow(
                                    item: item,
                                    isApiKey: store.isApiKeyNote(item),
                                    maskedApiKeyPreview: store.extractApiKeyNote(item)?
                                        .fields
                                        .first(where: \.isSecret)?
                                        .maskedValue
                                )
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                trailingSwipeActions(for: item)
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                leadingSwipeActions(for: item)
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
            .navigationTitle("Vault")
            .searchable(text: $splitViewModel.searchQuery, prompt: "Search vault")
            .refreshable {
                await splitViewModel.sync(store: store)
            }
            .navigationDestination(for: String.self) { itemId in
                iOSItemDetailContainerView(
                    store: store,
                    splitViewModel: splitViewModel,
                    clipboardBanner: clipboardBanner,
                    itemId: itemId
                )
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    folderFilterMenu
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task {
                            try? await store.lock()
                        }
                    } label: {
                        Image(systemName: "lock.fill")
                    }
                    .accessibilityLabel("Lock Vault")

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
            .sheet(isPresented: $splitViewModel.isNewApiKeySheetPresented) {
                iOSApiKeyEditorSheet(
                    store: store,
                    initialFolderId: splitViewModel.selectedFolderId
                ) { created in
                    splitViewModel.selectedItemId = created.id
                }
            }
            .sheet(item: $splitViewModel.presentedEditorMode) { mode in
                iOSItemEditorSheet(
                    store: store,
                    mode: mode,
                    initialFolderId: splitViewModel.selectedFolderId
                ) { saved in
                    splitViewModel.selectedItemId = saved.id
                }
            }
        }
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.categoryChips) { chip in
                    let isSelected = splitViewModel.selectedSection == chip.section
                    Button {
                        splitViewModel.selectedSection = chip.section
                        store.recordUserActivity()
                    } label: {
                        Label(chip.title, systemImage: chip.systemImage)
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
                }
            }
            .padding(.horizontal, 16)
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
        }
    }

    private var addMenu: some View {
        Menu {
            Button {
                splitViewModel.presentedEditorMode = .create(.login)
            } label: {
                Label("New Login", systemImage: "person.badge.key")
            }
            Button {
                splitViewModel.isNewApiKeySheetPresented = true
            } label: {
                Label("New API Key", systemImage: "key.horizontal")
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
    private func trailingSwipeActions(for item: FfiVaultItem) -> some View {
        if item.deletedDate != nil {
            Button("Delete", role: .destructive) {
                Task {
                    await splitViewModel.deletePermanently(id: item.id, store: store)
                }
            }
            Button("Restore") {
                Task {
                    await splitViewModel.restore(id: item.id, store: store)
                }
            }
            .tint(.blue)
        } else {
            Button(role: .destructive) {
                Task {
                    await splitViewModel.softDelete(id: item.id, store: store)
                }
            } label: {
                Label("Trash", systemImage: "trash")
            }

            if let secret = quickSecret(for: item) {
                Button {
                    clipboardBanner.copySensitive(
                        secret.value,
                        label: secret.label,
                        forItemId: item.id,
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
    private func leadingSwipeActions(for item: FfiVaultItem) -> some View {
        if item.deletedDate == nil {
            Button {
                Task {
                    await splitViewModel.toggleFavorite(item, store: store)
                }
            } label: {
                Label(
                    item.favorite ? "Unfavorite" : "Favorite",
                    systemImage: item.favorite ? "star.slash" : "star.fill"
                )
            }
            .tint(.yellow)

            if let username = item.login?.username, !username.isEmpty {
                Button {
                    clipboardBanner.copySensitive(
                        username,
                        label: "Username",
                        forItemId: item.id,
                        store: store
                    )
                } label: {
                    Label("User", systemImage: "person.crop.circle")
                }
                .tint(.indigo)
            }
        }
    }

    private func quickSecret(for item: FfiVaultItem) -> (label: String, value: String)? {
        if let extracted = store.extractApiKeyNote(item) {
            let details = StructuredApiKeyDetails.parse(from: item, extracted: extracted)
            if !details.apiKey.isEmpty {
                return ("API Key", details.apiKey)
            }
        }
        if let password = item.login?.password, !password.isEmpty {
            return ("Password", password)
        }
        if let number = item.card?.number, !number.isEmpty {
            return ("Card Number", number)
        }
        if let notes = item.notes, !notes.isEmpty {
            return ("Notes", notes)
        }
        return nil
    }
}

private struct iOSVaultItemRow: View {
    let item: FfiVaultItem
    let isApiKey: Bool
    let maskedApiKeyPreview: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(item.name)
                        .font(.body.weight(.medium))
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
            } else if isApiKey {
                Text("API")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.tint)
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
