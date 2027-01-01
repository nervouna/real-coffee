import LocalAuthentication
import RealCoffeeKit
import SwiftUI

struct iOSItemDetailContainerView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    let itemId: String
    let showsVaultItem: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var openingVersion: VaultStore.ItemVersion?
    @State private var isVisible = false
    @State private var editorMode: ItemEditorMode?
    @State private var source: iOSEnvironmentSource?

    init(
        store: VaultStore,
        splitViewModel: VaultSplitViewModel,
        clipboardBanner: ClipboardBannerController,
        itemId: String,
        showsVaultItem: Bool = false
    ) {
        self.store = store
        self.splitViewModel = splitViewModel
        self.clipboardBanner = clipboardBanner
        self.itemId = itemId
        self.showsVaultItem = showsVaultItem
        _openingVersion = State(initialValue: store.itemVersion(for: itemId))
    }

    private var editorBinding: Binding<ItemEditorMode?> {
        Binding(
            get: { editorMode },
            set: { replacement in
                if editorMode?.draft !== replacement?.draft {
                    editorMode?.draft.cancel()
                }
                editorMode = replacement
            }
        )
    }

    private var currentItem: FfiVaultItem? {
        iOSDetailAccess.itemForDisplay(itemId, openedAt: openingVersion, store: store)
    }

    var body: some View {
        ZStack {
            if let item = currentItem,
               let access = iOSDetailAccess(
                   store: store,
                   splitViewModel: splitViewModel,
                   itemId: itemId,
                   showsVaultItem: showsVaultItem
               ), access.isCurrent {
                iOSItemDetailView(
                    access: access,
                    clipboardBanner: clipboardBanner,
                    item: item,
                    editorMode: editorBinding,
                    source: $source
                )
                .environment(\.vaultDetailAccess, access.scope)
                .id(access.scope.target)
            } else if currentItem == nil {
                ContentUnavailableView(
                    "Item Unavailable",
                    systemImage: "questionmark.folder",
                    description: Text("This item was deleted or is no longer available.")
                )
            }
        }
        .sheet(item: editorBinding, onDismiss: closeIfMissing) { mode in
            iOSItemEditorSheet(store: store, mode: mode)
                .id(ObjectIdentifier(mode.draft))
        }
        .fullScreenCover(item: $source, onDismiss: closeIfMissing) { document in
            iOSEnvironmentSourceSheet(source: document)
        }
        .onAppear {
            isVisible = true
            guard currentItem != nil,
                  !showsVaultItem || splitViewModel.visibleVaultItemId?.utf8.elementsEqual(itemId.utf8) == true
            else {
                return
            }
            splitViewModel.openItemDetail(id: itemId)
            store.recordUserActivity()
        }
        .onDisappear {
            isVisible = false
            guard editorMode == nil, source == nil else { return }
            if showsVaultItem {
                splitViewModel.hideItemDetail(id: itemId, store: store)
            } else {
                splitViewModel.leaveItemDetail(id: itemId, store: store)
            }
        }
        .onChange(of: splitViewModel.selectedItemId) {
            keepSelected()
        }
        .onChange(of: store.status) {
            keepSelected()
        }
        .onChange(of: currentItem == nil) { _, missing in
            if missing { closeIfMissing() }
        }
    }

    private func closeIfMissing() {
        guard editorMode == nil, source == nil, currentItem == nil else { return }
        if showsVaultItem {
            guard splitViewModel.openVaultItemId?.utf8.elementsEqual(itemId.utf8) == true else { return }
            splitViewModel.closeVaultItem(store: store)
        } else if splitViewModel.selectedItemId == nil || splitViewModel.selectedItemId == itemId {
            dismiss()
        }
    }

    private func keepSelected() {
        guard currentItem != nil else { return }
        if showsVaultItem {
            splitViewModel.keepVaultItemDetailSelected(id: itemId, isVisible: isVisible, store: store)
        } else {
            splitViewModel.keepItemDetailSelected(id: itemId, isVisible: isVisible, store: store)
        }
    }
}

struct iOSItemDetailView: View {
    let access: iOSDetailAccess
    let clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    @Binding var editorMode: ItemEditorMode?
    @Binding var source: iOSEnvironmentSource?
    @State private var showsBarTitle = false
    @State private var trashRequest: DetailTrashConfirmation?
    @State private var deletion = PermanentDeletion()
    @State private var environmentNote: EnvironmentNote?
    @State private var environmentExport = iOSEnvironmentExport()

    private var store: VaultStore { access.store }
    private var splitViewModel: VaultSplitViewModel { access.splitViewModel }

    private var isInTrash: Bool {
        item.deletedDate != nil
    }

    private var folderName: String? {
        guard let folderId = item.folderId else {
            return nil
        }
        return store.folders.first(where: { $0.id == folderId })?.name
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: .zero) {
                heading
                if let errorMessage = splitViewModel.errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .padding(.top, iOSLayout.contentInset)
                }
                if access.canReadFields {
                    fieldSections(iOSItemDetailLayout(item: item))
                } else if access.isCurrent {
                    iOSRepromptGateSection(store: store, splitViewModel: splitViewModel)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(iOSLayout.contentInset)
            .environment(\.detailAccess, access)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityHidden(!access.isCurrent)
        .onDisappear { splitViewModel.hideSshPrivateKey(for: access.scope.target) }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .detailBarTitle(visible: showsBarTitle)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isInTrash {
                    favoriteButton
                    if access.canReadFields {
                        Button {
                            guard access.canReadFields, editorMode == nil, source == nil else { return }
                            environmentExport.close()
                            if let document = iOSEnvironmentSource(detail: access, editing: true) {
                                source = document
                            } else {
                                editorMode = .edit(item, access: access.scope)
                            }
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .accessibilityLabel("Edit")
                    }
                }
                moreMenu
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { access.canReadFields && splitViewModel.presentedLargeType(store: store) != nil },
            set: { if !$0, access.isCurrent { splitViewModel.dismissLargeType() } }
        )) {
            if access.canReadFields, let value = splitViewModel.presentedLargeType(store: store) {
                iOSLargeTypeView(value: value) {
                    if access.isCurrent { splitViewModel.dismissLargeType() }
                }
            }
        }
        .moveToTrashConfirmation(splitViewModel, store: store, origin: .detail, detailRequest: $trashRequest)
        .modifier(PermanentDeletionDialog(deletion: deletion, store: store, splitViewModel: splitViewModel))
        .modifier(iOSEnvironmentExportDialog(export: environmentExport))
    }

    private var favoriteButton: some View {
        Button {
            Task {
                guard access.isCurrent else { return }
                await splitViewModel.toggleFavorite(item, store: store)
            }
        } label: {
            if item.favorite {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow)
            } else {
                Image(systemName: "star")
            }
        }
        .accessibilityLabel(item.favorite ? "Remove from Favorites" : "Add to Favorites")
    }

    private var moreMenu: some View {
        Menu {
            if let environmentNote {
                let actions = variableActions(environmentNote)
                if actions.isAvailable {
                    Button("View Source", systemImage: "doc.text.magnifyingglass") {
                        guard actions.isAvailable, editorMode == nil, source == nil else { return }
                        environmentExport.close()
                        source = iOSEnvironmentSource(detail: access, editing: false)
                    }
                    Button("Copy All", systemImage: "doc.on.doc") {
                        actions.copy(.all)
                    }
                    if actions.canExport {
                        Button("Export .env", systemImage: "square.and.arrow.up") {
                            guard editorMode == nil, source == nil else { return }
                            environmentExport.stage(actions)
                        }
                    }
                }
            }
            if isInTrash {
                Button("Restore Item", systemImage: "arrow.uturn.backward") {
                    Task {
                        guard access.isCurrent else { return }
                        await splitViewModel.restore(id: item.id, store: store)
                    }
                }
                Button("Delete Permanently", systemImage: "trash", role: .destructive) {
                    guard access.isCurrent, access.scope.canDeletePermanently else { return }
                    deletion.stage(item, in: store, detail: access.scope)
                }
                .disabled(!access.scope.canDeletePermanently)
            } else {
                Button("Move to Trash", systemImage: "trash", role: .destructive) {
                    if let request = access.requestTrash() {
                        trashRequest = request
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
    }

    private func variableActions(_ note: EnvironmentNote) -> iOSEnvironmentActions {
        iOSEnvironmentActions(note: note, access: access, clipboardBanner: clipboardBanner)
    }

    private var heading: some View {
        HStack(alignment: .top, spacing: iOSLayout.controlInset) {
            iOSVaultItemIcon(store: store, item: item)
                .font(iOSLayout.detailIconFont)
                .foregroundStyle(.tint)
                .frame(width: iOSLayout.detailIconSize, height: iOSLayout.detailIconSize)
                .background(
                    Color.accentColor.opacity(0.18),
                    in: RoundedRectangle(cornerRadius: iOSLayout.detailIconRadius)
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: iOSLayout.detailHeaderGap) {
                Text(item.name)
                    .font(.title.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHidden(showsBarTitle)
                    .opacity(showsBarTitle ? 0 : 1)
                    .onGeometryChange(for: Bool.self) { proxy in
                        proxy.frame(in: .scrollView).maxY <= 0
                    } action: { isAboveViewport in
                        showsBarTitle = isAboveViewport
                    }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: iOSLayout.controlInset) { metadata }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: iOSLayout.labelGap) { metadata }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var metadata: some View {
        Text(iOSVaultRowAppearance.typeLabel(of: item))
        if let folderName, !folderName.isEmpty {
            HStack(spacing: iOSLayout.detailFolderGap) {
                Image(systemName: "folder")
                    .accessibilityHidden(true)
                Text(folderName)
            }
        }
        if isInTrash {
            Text("In Trash")
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func fieldSections(_ layout: iOSItemDetailLayout) -> some View {
        switch item.cipherType {
        case .login:
            if !layout.showsLoginSections {
                iOSApiCredentialDetailSection(
                    store: store,
                    clipboardBanner: clipboardBanner,
                    item: item,
                    rows: layout.apiCredentialRows
                )
            } else if let login = item.login {
                iOSLoginDetailSections(
                    store: store,
                    splitViewModel: splitViewModel,
                    clipboardBanner: clipboardBanner,
                    item: item,
                    login: login,
                    isInTrash: isInTrash
                )
            }
        case .card:
            if let card = item.card {
                iOSCardDetailSection(
                    store: store,
                    clipboardBanner: clipboardBanner,
                    item: item,
                    card: card
                )
            }
        case .identity:
            if let identity = item.identity {
                iOSIdentityDetailSection(
                    store: store,
                    clipboardBanner: clipboardBanner,
                    item: item,
                    identity: identity
                )
            }
        case .sshKey:
            iOSSshKeyDetailSection(
                actions: iOSSshKeyActions(
                    store: store,
                    splitViewModel: splitViewModel,
                    clipboardBanner: clipboardBanner,
                    target: access.scope.target
                )
            )
        case .secureNote, .other:
            EmptyView()
        }

        if !layout.customFields.isEmpty {
            iOSDetailGroup("Custom Fields") {
                ForEach(Array(layout.customFields.enumerated()), id: \.offset) { index, field in
                    iOSDetailFieldRow(
                        label: field.name ?? "Field",
                        value: field.value ?? "",
                        isSecret: field.fieldType == .hidden,
                        isCopyable: field.fieldType != .boolean,
                        largeType: access.largeTypeAction("field-\(index)")
                    ) { value in
                        clipboardBanner.copySensitive(
                            value,
                            label: field.name ?? "Field",
                            forItemId: item.id,
                            store: store
                        )
                    }
                }
            }
        }

        switch access.notesContent(retaining: environmentNote) {
        case .environment(let note):
            iOSEnvironmentNoteSection(actions: variableActions(note))
                .id(ObjectIdentifier(note))
                .onAppear { environmentNote = note }
                .onDisappear {
                    note.invalidate()
                    if environmentNote === note {
                        environmentNote = nil
                    }
                }
        case .plain(let notes):
            iOSDetailGroup("Notes") {
                let copyNotes = {
                    clipboardBanner.copySensitive(
                        notes,
                        label: "Notes",
                        forItemId: item.id,
                        store: store
                    )
                }
                iOSDetailRowTap(
                    menu: iOSDetailRowMenu(value: notes),
                    title: "Notes",
                    spokenValue: notes,
                    handlers: iOSDetailRowMenuHandlers(copy: copyNotes)
                ) {
                    Text(notes)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .detailRowMenu(
                    iOSDetailRowMenu(value: notes),
                    handlers: iOSDetailRowMenuHandlers(copy: copyNotes)
                )
                .detailRow()
            }
        case nil:
            EmptyView()
        }

        if !item.passwordHistory.isEmpty {
            iOSDetailGroup("Password History (\(item.passwordHistory.count))") {
                ForEach(Array(item.passwordHistory.enumerated()), id: \.offset) { _, entry in
                    iOSDetailFieldRow(
                        label: entry.lastUsedDate ?? "Previous password",
                        value: entry.password ?? "",
                        isSecret: true,
                        monospace: true
                    ) { value in
                        clipboardBanner.copySensitive(
                            value,
                            label: "Previous Password",
                            forItemId: item.id,
                            store: store
                        )
                    }
                }
            }
        }

        if !layout.dateLines.isEmpty {
            VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                ForEach(layout.dateLines, id: \.self) { line in
                    Text(line)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, iOSLayout.detailFieldInset)
            .padding(.top, iOSLayout.detailMetadataGap)
        }
    }
}

struct iOSDetailGroup<Content: View>: View {
    let title: String?
    let content: Content
    @Environment(\.pixelLength) private var pixelLength

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: iOSLayout.controlGap) {
            if let title {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, iOSLayout.detailFieldInset)
            }
            VStack(spacing: pixelLength) {
                content
            }
            .clipped()
            .padding(.horizontal, iOSLayout.detailFieldInset)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: iOSLayout.detailGroupRadius)
            )
        }
        .padding(.top, iOSLayout.contentInset)
    }
}

private extension View {
    @ViewBuilder
    func detailBarTitle(visible: Bool) -> some View {
        if #available(iOS 18, *) {
            toolbar(removing: visible ? nil : .title)
        } else {
            toolbar {
                if !visible {
                    ToolbarItem(placement: .principal) {
                        Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                    }
                }
            }
        }
    }
}

private struct iOSDetailSeparator: View {
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        Rectangle()
            .fill(Color(uiColor: .separator))
            .frame(height: pixelLength)
            .offset(y: pixelLength)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

extension View {
    func detailRow() -> some View {
        frame(maxWidth: .infinity, minHeight: iOSLayout.detailActionSize, alignment: .leading)
            .padding(.vertical, iOSLayout.detailRowInset)
            .overlay(alignment: .bottom) { iOSDetailSeparator() }
    }
}

struct iOSRepromptGateSection: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Environment(\.vaultDetailAccess) private var access
    @State private var password = ""
    @FocusState private var isPasswordFocused: Bool
    @State private var biometryType = iOSRepromptGateSection.deviceBiometryType()

    private var biometricAction: iOSRepromptBiometricAction {
        iOSRepromptBiometricAction(
            store: store,
            splitViewModel: splitViewModel,
            biometryType: biometryType,
            target: access?.target
        )
    }

    private static func deviceBiometryType() -> LABiometryType {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        return context.biometryType
    }

    var body: some View {
        iOSDetailGroup("Master Password Required") {
            SecureField("Master Password", text: $password)
                .focused($isPasswordFocused)
                .submitLabel(.go)
                .onSubmit(submit)
                .disabled(splitViewModel.isVerifyingReprompt)
                .detailRow()
            Button(action: submit) {
                HStack {
                    Text("Unlock")
                    if splitViewModel.isVerifyingReprompt {
                        Spacer()
                        ProgressView()
                    }
                }
                .detailRow()
                .contentShape(Rectangle())
            }
            .disabled(splitViewModel.isVerifyingReprompt || password.isEmpty)
            if let offer = biometricAction.offer {
                Button(offer.title, systemImage: offer.systemImage, action: submitBiometrics)
                    .disabled(splitViewModel.isVerifyingReprompt)
                    .detailRow()
            }
        }
        .onAppear {
            isPasswordFocused = true
        }
        if let message = splitViewModel.repromptErrorMessage {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.red)
                .padding(.horizontal, iOSLayout.detailFieldInset)
                .padding(.top, iOSLayout.detailMetadataGap)
        }
    }

    private func submit() {
        Task {
            guard access?.isCurrent == true, !splitViewModel.isVerifyingReprompt,
                  let item = splitViewModel.selectedItem(in: store)
            else { return }
            splitViewModel.repromptPassword = password
            password = ""
            await splitViewModel.submitRepromptPassword(for: item, store: store)
        }
    }

    private func submitBiometrics() {
        guard access?.isCurrent == true else { return }
        let action = biometricAction
        Task {
            guard access?.isCurrent == true else { return }
            _ = await action.run()
        }
    }
}

private struct iOSLoginDetailSections: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let login: FfiVaultLogin
    let isInTrash: Bool
    @Environment(\.detailAccess) private var access
    @State private var pendingPasskey: PasskeyDeletion?

    private struct PasskeyDeletion {
        let index: Int
        let site: String
        let target: iOSDetailAccess
    }

    var body: some View {
        let username = login.username.flatMap { $0.isEmpty ? nil : $0 }
        let password = login.password.flatMap { $0.isEmpty ? nil : $0 }
        let hasCode = login.totp?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if username != nil || password != nil || hasCode {
            iOSDetailGroup {
                if let username {
                    iOSDetailFieldRow(label: "Username", value: username, isSecret: false) { value in
                        clipboardBanner.copySensitive(value, label: "Username", forItemId: item.id, store: store)
                    }
                }
                if let password {
                    iOSDetailFieldRow(
                        label: "Password",
                        value: password,
                        isSecret: true,
                        monospace: true,
                        weakStrength: WeakPasswordDisclosure.strength(for: password),
                        largeType: access?.largeTypeAction("password")
                    ) { value in
                        clipboardBanner.copySensitive(value, label: "Password", forItemId: item.id, store: store)
                    }
                }
                if hasCode {
                    iOSTotpCodeRow(store: store, clipboardBanner: clipboardBanner, item: item)
                        .contextMenu {
                            if let action = access?.largeTypeAction("totp") {
                                Button("Show in Large Type", systemImage: "textformat.size", action: action)
                            }
                        }
                        .detailRow()
                }
            }
        }

        let addresses = login.uris.compactMap(\.uri).filter { !$0.isEmpty }
        if !addresses.isEmpty {
            iOSDetailGroup {
                ForEach(Array(addresses.enumerated()), id: \.offset) { _, uri in
                    iOSDetailAddressRow(
                        store: store,
                        clipboardBanner: clipboardBanner,
                        item: item,
                        uri: uri,
                        title: "Website",
                        copyLabel: "URL"
                    )
                }
            }
        }

        if !login.fido2Credentials.isEmpty {
            iOSDetailGroup("Passkeys (\(login.fido2Credentials.count))") {
                ForEach(Array(login.fido2Credentials.enumerated()), id: \.offset) { index, passkey in
                    iOSPasskeyDetailRow(
                        passkey: passkey,
                        canDelete: !isInTrash,
                        onDelete: {
                            guard let access, access.canReadFields else { return }
                            let site = passkey.rpId.flatMap { $0.isEmpty ? nil : $0 } ?? "this site"
                            pendingPasskey = PasskeyDeletion(index: index, site: site, target: access)
                        }
                    )
                    .detailRow()
                }
            }
            .confirmationDialog(
                "Delete passkey for \"\(pendingPasskey?.site ?? "this site")\"?",
                isPresented: Binding(
                    get: { pendingPasskey?.target.canReadFields == true },
                    set: { if !$0 { pendingPasskey = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingPasskey
            ) { request in
                Button("Delete Passkey", role: .destructive) {
                    Task {
                        guard request.target.canReadFields, let current = request.target.item,
                              current.deletedDate == nil
                        else { return }
                        await splitViewModel.deletePasskey(at: request.index, from: current, store: store)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("You will no longer be able to sign in with this passkey unless you register a new one.")
            }
        }
    }
}

private struct iOSApiCredentialDetailSection: View {
    @Bindable var store: VaultStore
    @Environment(\.detailAccess) private var access
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let rows: [ApiCredentialRow]

    var body: some View {
        if !rows.isEmpty {
            iOSDetailGroup {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    if row.isEndpoint {
                        iOSDetailAddressRow(
                            store: store,
                            clipboardBanner: clipboardBanner,
                            item: item,
                            uri: row.value,
                            title: "Endpoint",
                            copyLabel: "Endpoint"
                        )
                    } else {
                        iOSDetailFieldRow(
                            label: row.title,
                            value: row.value,
                            isSecret: row.isSecret,
                            monospace: row.isSecret,
                            note: row.note,
                            largeType: row.title == "Credential" ? access?.largeTypeAction("password") : nil
                        ) { value in
                            clipboardBanner.copySensitive(value, label: row.title, forItemId: item.id, store: store)
                        }
                    }
                }
            }
        }
    }
}

private struct iOSDetailAddressRow: View {
    let store: VaultStore
    let clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let uri: String
    let title: String
    let copyLabel: String

    var body: some View {
        let menu = iOSDetailRowMenu(kind: .link, value: uri)
        let handlers = iOSDetailRowMenuHandlers(copy: copyAddress)
        iOSDetailRowTap(menu: menu, title: title, spokenValue: uri, handlers: handlers) {
            VStack(alignment: .leading, spacing: iOSLayout.labelGap) {
                Text(title)
                    .font(iOSLayout.detailLabelFont)
                    .foregroundStyle(.secondary)
                Text(uri)
                    .foregroundStyle(menu.openURL == nil ? Color.primary : Color.accentColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .detailRowMenu(menu, handlers: handlers)
        .detailRow()
    }

    private func copyAddress() {
        clipboardBanner.copySensitive(uri, label: copyLabel, forItemId: item.id, store: store)
    }
}

private struct iOSPasskeyDetailRow: View {
    let passkey: FfiVaultFido2Credential
    let canDelete: Bool
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: iOSLayout.detailMetadataGap) {
            Image(systemName: "person.badge.key.fill")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: iOSLayout.detailHeaderGap) {
                Text(passkey.rpId ?? "Unknown Relying Party")
                    .fontWeight(.medium)
                    .textSelection(.enabled)
                if let userName = passkey.userName, !userName.isEmpty {
                    Text(userName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let creationDate = passkey.creationDate, !creationDate.isEmpty {
                    Text("Created: \(vaultDateDisplayText(creationDate))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if canDelete {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .frame(width: iOSLayout.detailActionSize, height: iOSLayout.detailActionSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete Passkey")
            }
        }
    }
}

private struct iOSCardDetailSection: View {
    @Bindable var store: VaultStore
    @Environment(\.detailAccess) private var access
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let card: FfiVaultCard

    var body: some View {
        let values = [card.cardholderName, card.number, card.brand, card.expMonth, card.expYear, card.code]
        if values.contains(where: { $0?.isEmpty == false }) {
            iOSDetailGroup { rows }
        }
    }

    @ViewBuilder
    private var rows: some View {
        if let name = card.cardholderName, !name.isEmpty {
            iOSDetailFieldRow(label: "Cardholder", value: name, isSecret: false) {
                clipboardBanner.copySensitive($0, label: "Cardholder", forItemId: item.id, store: store)
            }
        }
        if let number = card.number, !number.isEmpty {
            iOSDetailFieldRow(
                label: "Number",
                value: number,
                isSecret: true,
                monospace: true,
                badge: card.brand.flatMap { $0.isEmpty ? nil : $0 },
                format: CardNumberGrouping.grouped,
                largeType: access?.largeTypeAction("card-number")
            ) {
                clipboardBanner.copySensitive($0, label: "Card Number", forItemId: item.id, store: store)
            }
        }
        if let brand = iOSCardBrandFallback.brandRow(brand: card.brand, number: card.number) {
            iOSPlainDetailRow(label: "Brand", value: brand)
        }
        let expiration = [card.expMonth, card.expYear]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        if !expiration.isEmpty {
            iOSDetailFieldRow(label: "Expiration", value: expiration, isSecret: false) {
                clipboardBanner.copySensitive($0, label: "Expiration", forItemId: item.id, store: store)
            }
        }
        if let code = card.code, !code.isEmpty {
            iOSDetailFieldRow(
                label: "Security Code",
                value: code,
                isSecret: true,
                monospace: true,
                largeType: access?.largeTypeAction("card-code")
            ) {
                clipboardBanner.copySensitive($0, label: "Security Code", forItemId: item.id, store: store)
            }
        }
    }
}

private struct iOSIdentityDetailSection: View {
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let identity: FfiVaultIdentity

    var body: some View {
        let rows: [(String, String?, Bool)] = [
            ("Title", identity.title, false),
            ("First Name", identity.firstName, false),
            ("Middle Name", identity.middleName, false),
            ("Last Name", identity.lastName, false),
            ("Username", identity.username, false),
            ("Company", identity.company, false),
            ("Email", identity.email, false),
            ("Phone", identity.phone, false),
            ("Address 1", identity.address1, false),
            ("Address 2", identity.address2, false),
            ("Address 3", identity.address3, false),
            ("City", identity.city, false),
            ("State", identity.state, false),
            ("Postal Code", identity.postalCode, false),
            ("Country", identity.country, false),
            ("SSN", identity.ssn, true),
            ("Passport Number", identity.passportNumber, true),
            ("License Number", identity.licenseNumber, true),
        ]
        if rows.contains(where: { $0.1?.isEmpty == false }) {
            iOSDetailGroup {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    if let value = row.1, !value.isEmpty {
                        iOSDetailFieldRow(
                            label: row.0,
                            value: value,
                            isSecret: row.2,
                            monospace: row.2
                        ) { copied in
                            clipboardBanner.copySensitive(copied, label: row.0, forItemId: item.id, store: store)
                        }
                    }
                }
            }
        }
    }
}

private struct iOSTotpCodeRow: View {
    @Environment(\.detailAccess) private var access
    @ScaledMetric(relativeTo: .footnote) private var countdownSize: CGFloat = 28
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let timestamp = UInt64(max(0, context.date.timeIntervalSince1970))
            if access?.canReadFields == true, let totp = try? store.totpCode(for: item, timestampSecs: timestamp) {
                let unit = totp.remainingSeconds == 1 ? "second" : "seconds"
                let progress = totp.periodSeconds > 0
                    ? Double(totp.remainingSeconds) / Double(totp.periodSeconds)
                    : 0
                iOSDetailRowTap(
                    menu: iOSDetailRowMenu(value: totp.code),
                    title: "Verification Code",
                    spokenValue: "\(formatTotp(totp.code)), \(totp.remainingSeconds) \(unit) remaining",
                    handlers: iOSDetailRowMenuHandlers(copy: {
                        try? clipboardBanner.copyTotp(
                            for: item,
                            timestampSecs: timestamp,
                            store: store,
                            now: context.date
                        )
                    })
                ) {
                    HStack(spacing: iOSLayout.controlInset) {
                        VStack(alignment: .leading, spacing: iOSLayout.labelGap) {
                            Text("Verification Code")
                                .font(iOSLayout.detailLabelFont)
                                .foregroundStyle(.secondary)
                            Text(formatTotp(totp.code))
                                .font(.system(.title3, design: .monospaced).weight(.semibold))
                        }

                        Spacer()

                        ZStack {
                            Circle()
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 3)
                            Circle()
                                .trim(from: 0, to: progress)
                                .stroke(
                                    totp.remainingSeconds <= 5 ? Color.red : Color.accentColor,
                                    style: StrokeStyle(lineWidth: 3, lineCap: .round)
                                )
                                .rotationEffect(.degrees(-90))
                            Text("\(totp.remainingSeconds)")
                                .font(.footnote.monospacedDigit().weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .frame(width: countdownSize, height: countdownSize)
                    }
                }
            } else if access?.canReadFields == true {
                Text("Invalid TOTP secret")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func formatTotp(_ code: String) -> String {
        if code.count == 6 {
            let split = code.index(code.startIndex, offsetBy: 3)
            return "\(code[..<split]) \(code[split...])"
        }
        if code.count == 8 {
            let split = code.index(code.startIndex, offsetBy: 4)
            return "\(code[..<split]) \(code[split...])"
        }
        return code
    }
}

private struct iOSSshKeyDetailSection: View {
    let actions: iOSSshKeyActions

    var body: some View {
        iOSDetailGroup {
            iOSSshPrivateKeyRow(actions: actions)
                .detailRow()
            if let publicKey = actions.item?.sshKey?.publicKey, !publicKey.isEmpty {
                iOSDetailFieldRow(label: "Public Key", value: publicKey, isSecret: false, monospace: true) { _ in
                    actions.copyPublicKey()
                }
            }
            if let fingerprint = actions.item?.sshKey?.keyFingerprint, !fingerprint.isEmpty {
                iOSDetailFieldRow(label: "Fingerprint", value: fingerprint, isSecret: false, monospace: true) { _ in
                    actions.copyFingerprint()
                }
            }
        }
    }
}

private struct iOSSshPrivateKeyRow: View {
    @Environment(\.detailAccess) private var access
    let actions: iOSSshKeyActions

    var body: some View {
        let revealed = actions.revealedPrivateKey
        HStack(alignment: .center, spacing: .zero) {
            iOSDetailRowTap(
                menu: iOSDetailRowMenu(value: revealed ?? hiddenValueMask, isSecret: true, isRevealed: revealed != nil),
                title: "Private Key",
                spokenValue: revealed ?? "hidden",
                handlers: iOSDetailRowMenuHandlers(copy: {
                    Task {
                        guard access?.canReadFields == true else { return }
                        await actions.copyPrivateKeyWithoutRevealing()
                    }
                })
            ) {
                VStack(alignment: .leading, spacing: iOSLayout.labelGap) {
                    Text("Private Key")
                        .font(iOSLayout.detailLabelFont)
                        .foregroundStyle(.secondary)
                    Text(revealed ?? hiddenValueMask)
                        .font(.system(.body, design: .monospaced))
                }
            }

            iOSRevealButton(isRevealed: revealed != nil) {
                if revealed != nil {
                    actions.hidePrivateKey()
                } else {
                    Task {
                        guard access?.canReadFields == true else { return }
                        _ = await actions.revealPrivateKey()
                    }
                }
            }
        }
    }
}

private let hiddenValueMask = "••••••••••••"

struct iOSRevealButton: View {
    @Environment(\.detailAccess) private var access
    let isRevealed: Bool
    var target: String?
    let action: () -> Void

    var body: some View {
        let title = isRevealed ? "Hide" : "Reveal"
        Button {
            guard access?.canReadFields == true else { return }
            action()
        } label: {
            Image(systemName: isRevealed ? "eye.slash" : "eye")
                .font(.title3.weight(.medium))
                .foregroundStyle(.tint)
                .frame(width: iOSLayout.detailActionSize, height: iOSLayout.detailActionSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(target.map { "\(title) \($0)" } ?? title)
    }
}

private struct iOSPlainDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: iOSLayout.labelGap) {
            Text(label)
                .font(iOSLayout.detailLabelFont)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .detailRow()
    }
}

private struct iOSDetailFieldRow: View {
    let label: String
    let value: String
    let isSecret: Bool
    var isCopyable: Bool = true
    var monospace: Bool = false
    var badge: String?
    var weakStrength: FfiPasswordStrength?
    var note: String?
    var format: (String) -> String = { $0 }
    var largeType: (() -> Void)?
    let onCopy: (String) -> Void
    @Environment(\.detailAccess) private var access
    @State private var revealedFor: iOSDetailAccess?

    private var isRevealed: Bool {
        revealedFor?.canReadFields == true
    }

    private func toggleReveal() {
        guard let access, access.canReadFields else { return }
        revealedFor = isRevealed ? nil : access
    }

    private var presentation: iOSDetailFieldPresentation {
        iOSDetailFieldPresentation(value: value, format: format)
    }

    private var menu: iOSDetailRowMenu {
        iOSDetailRowMenu(
            value: isCopyable ? value : "",
            isSecret: isSecret,
            isRevealed: isRevealed,
            offersLargeType: largeType != nil
        )
    }

    private var handlers: iOSDetailRowMenuHandlers {
        iOSDetailRowMenuHandlers(
            copy: { onCopy(presentation.copied) },
            toggleReveal: toggleReveal,
            showInLargeType: largeType
        )
    }

    var body: some View {
        let visible = menu.visibleValue(presentation.displayed, access: access?.scope)
        VStack(alignment: .leading, spacing: iOSLayout.detailNoteGap) {
            HStack(alignment: .center, spacing: .zero) {
                iOSDetailRowTap(
                    menu: menu,
                    title: label,
                    spokenValue: visible ?? "hidden",
                    handlers: handlers
                ) {
                    VStack(alignment: .leading, spacing: iOSLayout.labelGap) {
                        Text(label)
                            .font(iOSLayout.detailLabelFont)
                            .foregroundStyle(.secondary)
                        Text(visible ?? hiddenValueMask)
                            .font(monospace ? .system(.body, design: .monospaced) : .body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let badge {
                    Text(badge)
                        .font(iOSLayout.detailLabelFont)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, iOSLayout.controlGap)
                        .padding(.vertical, iOSLayout.textGap)
                        .background(.quaternary, in: Capsule())
                        .accessibilityIdentifier("card-brand-badge")
                }

                if isSecret {
                    iOSRevealButton(isRevealed: isRevealed, action: toggleReveal)
                }
            }
            if let weakStrength {
                StrengthBadge(strength: weakStrength)
            }
            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .detailRowMenu(menu, handlers: handlers)
        .detailRow()
    }
}
