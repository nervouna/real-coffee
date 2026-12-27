import LocalAuthentication
import RealCoffeeKit
import SwiftUI

struct iOSItemDetailContainerView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    let itemId: String
    var showsVaultItem = false
    @Environment(\.dismiss) private var dismiss
    @State private var isVisible = false
    @State private var editorMode: ItemEditorMode?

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
        store.publishedItem(for: itemId)
    }

    var body: some View {
        ZStack {
            if let item = currentItem,
               let access = VaultDetailAccess(store: store, model: splitViewModel, id: item.id) {
                iOSItemDetailView(
                    store: store,
                    splitViewModel: splitViewModel,
                    clipboardBanner: clipboardBanner,
                    item: item,
                    access: access,
                    editorMode: editorBinding
                )
                .environment(\.vaultDetailAccess, access)
                .id(access.target)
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
        }
        .onAppear {
            isVisible = true
            splitViewModel.openItemDetail(id: itemId)
            store.recordUserActivity()
        }
        .onDisappear {
            isVisible = false
            guard editorMode == nil else { return }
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
        guard editorMode == nil, currentItem == nil else { return }
        if showsVaultItem {
            splitViewModel.closeVaultItem(store: store)
        } else {
            dismiss()
        }
    }

    private func keepSelected() {
        if showsVaultItem {
            splitViewModel.keepVaultItemDetailSelected(id: itemId, isVisible: isVisible, store: store)
        } else {
            splitViewModel.keepItemDetailSelected(id: itemId, isVisible: isVisible, store: store)
        }
    }
}

struct iOSItemDetailView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let access: VaultDetailAccess
    @Binding var editorMode: ItemEditorMode?
    @State private var isConfirmingPermanentDelete = false

    private var isInTrash: Bool {
        item.deletedDate != nil
    }

    private var folderName: String? {
        guard let folderId = item.folderId else {
            return nil
        }
        return store.folders.first(where: { $0.id == folderId })?.name
    }

    private var layout: iOSItemDetailLayout {
        iOSItemDetailLayout(item: item)
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    Text(layout.typeTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    if let folderName {
                        Label(folderName, systemImage: "folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if isInTrash {
                        Text("In Trash")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.red)
                    }
                }
                .padding(.vertical, 4)
            }

            if let errorMessage = splitViewModel.errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            if access.canReadFields {
                fieldSections
            } else if access.isCurrent {
                iOSRepromptGateSection(store: store, splitViewModel: splitViewModel)
            }

            Section {
                if isInTrash {
                    Button("Restore Item") {
                        Task {
                            guard access.isCurrent else { return }
                            await splitViewModel.restore(id: item.id, store: store)
                        }
                    }
                    Button("Delete Permanently", role: .destructive) {
                        guard access.isCurrent else { return }
                        isConfirmingPermanentDelete = true
                    }
                } else {
                    Button("Move to Trash", role: .destructive) {
                        guard access.isCurrent else { return }
                        splitViewModel.requestTrash(item, from: .detail, store: store)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityHidden(!access.isCurrent)
        .onDisappear { splitViewModel.hideSshPrivateKey(for: access.target) }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !isInTrash {
                ToolbarItemGroup(placement: .topBarTrailing) {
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

                    if access.canReadFields {
                        Button {
                            guard access.canReadFields else { return }
                            editorMode = .edit(item, access: access)
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .accessibilityLabel("Edit")
                    }
                }
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { access.canReadFields && splitViewModel.presentedLargeType(store: store) != nil },
            set: { if !$0, access.isCurrent { splitViewModel.dismissLargeType() } }
        )) {
            if access.canReadFields, let value = splitViewModel.presentedLargeType(store: store) {
                iOSLargeTypeView(value: value) {
                    guard access.isCurrent else { return }
                    splitViewModel.dismissLargeType()
                }
            }
        }
        .moveToTrashConfirmation(splitViewModel, store: store, origin: .detail)
        .confirmationDialog(
            "Permanently delete \"\(item.name)\"?",
            isPresented: $isConfirmingPermanentDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Permanently", role: .destructive) {
                Task {
                    guard access.isCurrent else { return }
                    await splitViewModel.deletePermanently(id: item.id, store: store)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This item will be permanently removed and cannot be recovered.")
        }
    }

    @ViewBuilder
    private var fieldSections: some View {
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
                    target: access.target
                )
            )
        case .secureNote, .other:
            EmptyView()
        }

        if !layout.customFields.isEmpty {
            Section("Custom Fields") {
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

        if let notes = item.notes, !notes.isEmpty {
            Section {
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
                }
                .detailRowMenu(
                    iOSDetailRowMenu(value: notes),
                    handlers: iOSDetailRowMenuHandlers(copy: copyNotes)
                )
            } header: {
                Text("Notes")
            }
        }

        if !item.passwordHistory.isEmpty {
            Section("Password History (\(item.passwordHistory.count))") {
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

        if !dateLines.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(dateLines, id: \.self) { line in
                        Text(line)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowBackground(Color.clear)
            }
        }
    }

    private var dateLines: [String] {
        var lines: [String] = []
        if let revisionDate = item.revisionDate {
            lines.append("Updated \(vaultDateDisplayText(revisionDate))")
        }
        if let creationDate = item.creationDate {
            lines.append("Created \(vaultDateDisplayText(creationDate))")
        }
        if let deletedDate = item.deletedDate {
            lines.append("Deleted \(deletedDate)")
        }
        return lines
    }
}

struct iOSRepromptGateSection: View {
    @Environment(\.vaultDetailAccess) private var access
    @State private var password = ""
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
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
        Section {
            SecureField("Master Password", text: $password)
                .focused($isPasswordFocused)
                .submitLabel(.go)
                .onSubmit(submit)
                .disabled(splitViewModel.isVerifyingReprompt)
            Button(action: submit) {
                HStack {
                    Text("Unlock")
                    if splitViewModel.isVerifyingReprompt {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(splitViewModel.isVerifyingReprompt || password.isEmpty)
            if let offer = biometricAction.offer {
                Button(offer.title, systemImage: offer.systemImage, action: submitBiometrics)
                    .disabled(splitViewModel.isVerifyingReprompt)
            }
        } header: {
            Text("Master Password Required")
        } footer: {
            if let message = splitViewModel.repromptErrorMessage {
                Text(message)
                    .foregroundStyle(.red)
            }
        }
        .onAppear {
            isPasswordFocused = true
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
            _ = await action.run()
        }
    }
}

private struct iOSLoginDetailSections: View {
    @Environment(\.vaultDetailAccess) private var access
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let login: FfiVaultLogin
    let isInTrash: Bool
    @State private var pendingDeletePasskeyIndex: Int?

    private var pendingDeletePasskeyRpId: String {
        guard let index = pendingDeletePasskeyIndex,
              index >= 0,
              index < login.fido2Credentials.count,
              let rpId = login.fido2Credentials[index].rpId,
              !rpId.isEmpty
        else {
            return "this site"
        }
        return rpId
    }

    private func copyWebsite(_ uri: String) {
        clipboardBanner.copySensitive(uri, label: "URL", forItemId: item.id, store: store)
    }

    var body: some View {
        Section("Credentials") {
            if let username = login.username, !username.isEmpty {
                iOSDetailFieldRow(
                    label: "Username",
                    value: username,
                    isSecret: false
                ) { value in
                    clipboardBanner.copySensitive(
                        value,
                        label: "Username",
                        forItemId: item.id,
                        store: store
                    )
                }
            }

            if let password = login.password, !password.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    iOSDetailFieldRow(
                        label: "Password",
                        value: password,
                        isSecret: true,
                        monospace: true,
                        largeType: access?.largeTypeAction("password")
                    ) { value in
                        clipboardBanner.copySensitive(
                            value,
                            label: "Password",
                            forItemId: item.id,
                            store: store
                        )
                    }
                    if let weakStrength = WeakPasswordDisclosure.strength(for: password) {
                        StrengthBadge(strength: weakStrength)
                    }
                }
            }

            if let totp = login.totp?.trimmingCharacters(in: .whitespacesAndNewlines), !totp.isEmpty {
                iOSTotpCodeRow(
                    store: store,
                    clipboardBanner: clipboardBanner,
                    item: item
                )
                .iOSLargeTypeContextMenu(access?.largeTypeAction("totp"))
            }
        }

        if !login.fido2Credentials.isEmpty {
            Section("Passkeys (\(login.fido2Credentials.count))") {
                ForEach(Array(login.fido2Credentials.enumerated()), id: \.offset) { index, passkey in
                    iOSPasskeyDetailRow(
                        passkey: passkey,
                        canDelete: !isInTrash,
                        onDelete: {
                            guard access?.canReadFields == true else { return }
                            pendingDeletePasskeyIndex = index
                        }
                    )
                }
            }
            .confirmationDialog(
                "Delete passkey for \"\(pendingDeletePasskeyRpId)\"?",
                isPresented: Binding(
                    get: { pendingDeletePasskeyIndex != nil },
                    set: { presented in
                        if !presented {
                            pendingDeletePasskeyIndex = nil
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete Passkey", role: .destructive) {
                    if let index = pendingDeletePasskeyIndex {
                        pendingDeletePasskeyIndex = nil
                        Task {
                            guard access?.canReadFields == true else { return }
                            await splitViewModel.deletePasskey(at: index, from: item, store: store)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingDeletePasskeyIndex = nil
                }
            } message: {
                Text("You will no longer be able to sign in with this passkey unless you register a new one.")
            }
        }

        if !login.uris.isEmpty {
            Section("Websites") {
                ForEach(Array(login.uris.enumerated()), id: \.offset) { _, entry in
                    if let uri = entry.uri, !uri.isEmpty {
                        iOSDetailRowTap(
                            menu: iOSDetailRowMenu(kind: .link, value: uri),
                            title: "Website",
                            spokenValue: uri,
                            handlers: iOSDetailRowMenuHandlers(copy: { copyWebsite(uri) })
                        ) {
                            Text(uri)
                                .lineLimit(2)
                        }
                        .detailRowMenu(
                            iOSDetailRowMenu(kind: .link, value: uri),
                            handlers: iOSDetailRowMenuHandlers(copy: { copyWebsite(uri) })
                        )
                    }
                }
            }
        }
    }
}

private struct iOSApiCredentialDetailSection: View {
    @Environment(\.vaultDetailAccess) private var access
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let rows: [ApiCredentialRow]

    var body: some View {
        if !rows.isEmpty {
            Section {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 4) {
                        if row.isEndpoint {
                            iOSEndpointRow(
                                store: store,
                                clipboardBanner: clipboardBanner,
                                item: item,
                                uri: row.value
                            )
                        } else {
                            iOSDetailFieldRow(
                                label: row.title,
                                value: row.value,
                                isSecret: row.isSecret,
                                monospace: row.isSecret,
                                largeType: row.title == "Credential" ? access?.largeTypeAction("password") : nil
                            ) { value in
                                clipboardBanner.copySensitive(
                                    value,
                                    label: row.title,
                                    forItemId: item.id,
                                    store: store
                                )
                            }
                        }
                        if let note = row.note {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
    }
}

private struct iOSEndpointRow: View {
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let uri: String

    var body: some View {
        iOSDetailRowTap(
            menu: iOSDetailRowMenu(kind: .link, value: uri),
            title: "Endpoint",
            spokenValue: uri,
            handlers: iOSDetailRowMenuHandlers(copy: copyEndpoint)
        ) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Endpoint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(uri)
                    .lineLimit(2)
            }
        }
        .detailRowMenu(
            iOSDetailRowMenu(kind: .link, value: uri),
            handlers: iOSDetailRowMenuHandlers(copy: copyEndpoint)
        )
    }

    private func copyEndpoint() {
        clipboardBanner.copySensitive(uri, label: "Endpoint", forItemId: item.id, store: store)
    }
}

private struct iOSPasskeyDetailRow: View {
    let passkey: FfiVaultFido2Credential
    let canDelete: Bool
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "person.badge.key.fill")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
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
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete Passkey")
            }
        }
    }
}

private struct iOSCardDetailSection: View {
    @Environment(\.vaultDetailAccess) private var access
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let card: FfiVaultCard

    var body: some View {
        Section {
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
}

private struct iOSIdentityDetailSection: View {
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let identity: FfiVaultIdentity

    var body: some View {
        Section {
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
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                if let value = row.1, !value.isEmpty {
                    iOSDetailFieldRow(
                        label: row.0,
                        value: value,
                        isSecret: row.2,
                        monospace: row.2
                    ) { copied in
                        clipboardBanner.copySensitive(
                            copied,
                            label: row.0,
                            forItemId: item.id,
                            store: store
                        )
                    }
                }
            }
        }
    }
}

private struct iOSTotpCodeRow: View {
    @Environment(\.vaultDetailAccess) private var access
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let timestamp = UInt64(max(0, context.date.timeIntervalSince1970))
            if access?.canReadFields == true, let totp = try? store.totpCode(for: item, timestampSecs: timestamp) {
                let progress = totp.periodSeconds > 0
                    ? Double(totp.remainingSeconds) / Double(totp.periodSeconds)
                    : 0
                iOSDetailRowTap(
                    menu: iOSDetailRowMenu(value: totp.code),
                    title: "Verification Code",
                    spokenValue: formatTotp(totp.code),
                    handlers: iOSDetailRowMenuHandlers(copy: {
                        try? clipboardBanner.copyTotp(
                            for: item,
                            timestampSecs: timestamp,
                            store: store,
                            now: context.date
                        )
                    })
                ) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Verification Code (TOTP)")
                                .font(.caption.weight(.semibold))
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
                                .font(.caption2.monospacedDigit())
                        }
                        .frame(width: 28, height: 28)
                    }
                }
            } else {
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
        Section {
            iOSSshPrivateKeyRow(actions: actions)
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
    let actions: iOSSshKeyActions

    var body: some View {
        let revealed = actions.revealedPrivateKey
        HStack(alignment: .center, spacing: 0) {
            iOSDetailRowTap(
                menu: iOSDetailRowMenu(value: revealed ?? hiddenValueMask, isSecret: true, isRevealed: revealed != nil),
                title: "Private Key",
                spokenValue: revealed ?? "hidden",
                handlers: iOSDetailRowMenuHandlers(copy: {
                    Task {
                        await actions.copyPrivateKeyWithoutRevealing()
                    }
                })
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Private Key")
                        .font(.caption.weight(.semibold))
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
                        _ = await actions.revealPrivateKey()
                    }
                }
            }
        }
    }
}

private let hiddenValueMask = "••••••••••••"

private struct iOSRevealButton: View {
    @Environment(\.vaultDetailAccess) private var access
    let isRevealed: Bool
    let action: () -> Void

    var body: some View {
        Button {
            guard access?.canReadFields == true else { return }
            action()
        } label: {
            Image(systemName: isRevealed ? "eye.slash" : "eye")
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(isRevealed ? "Hide" : "Reveal")
    }
}

private struct iOSPlainDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct iOSDetailFieldRow: View {
    @Environment(\.vaultDetailAccess) private var access
    let label: String
    let value: String
    let isSecret: Bool
    var isCopyable: Bool = true
    var monospace: Bool = false
    var badge: String?
    var format: (String) -> String = { $0 }
    var largeType: (() -> Void)?
    let onCopy: (String) -> Void
    @State private var isRevealed = false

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
            toggleReveal: { isRevealed.toggle() },
            showInLargeType: largeType
        )
    }

    var body: some View {
        let visible = menu.visibleValue(presentation.displayed, access: access)
        HStack(alignment: .center, spacing: 0) {
            iOSDetailRowTap(
                menu: menu,
                title: label,
                spokenValue: visible ?? "hidden",
                handlers: handlers
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(visible ?? hiddenValueMask)
                        .font(monospace ? .system(.body, design: .monospaced) : .body)
                }
            }

            if let badge {
                Text(badge)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .accessibilityIdentifier("card-brand-badge")
            }

            if isSecret {
                iOSRevealButton(isRevealed: isRevealed) {
                    isRevealed.toggle()
                }
            }
        }
        .detailRowMenu(menu, handlers: handlers)
    }
}
