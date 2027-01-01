import AppKit
import RealCoffeeKit
import SwiftUI

extension EnvironmentValues {
    @Entry var vaultCopyContext: VaultMenuContext? = nil
}

struct ItemDetailView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem

    var body: some View {
        if splitViewModel.presentation.showsDetails,
           let access = VaultDetailAccess(store: store, model: splitViewModel, id: item.id),
           let current = store.publishedItem(for: item.id) {
            ItemDetailContent(store: store, splitViewModel: splitViewModel, item: current, access: access)
                .environment(\.vaultDetailAccess, access)
                .environment(\.openURL, OpenURLAction { _ in
                    access.canReadFields ? .systemAction : .discarded
                })
                .id(access.target)
        }
    }
}

private struct ItemDetailContent: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let access: VaultDetailAccess
    @State private var deletion = PermanentDeletion()

    var body: some View {
        Group {
            if access.canReadFields {
                RevealedItemDetailView(
                    store: store,
                    splitViewModel: splitViewModel,
                    item: item,
                    deletion: deletion
                )
            } else if access.isCurrent {
                RepromptGateView(
                    store: store,
                    splitViewModel: splitViewModel,
                    item: item,
                    deletion: deletion
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onDisappear { splitViewModel.hideSshPrivateKey(for: access.target) }
        .moveToTrashConfirmation(splitViewModel, store: store, origin: .detail)
        .modifier(PermanentDeletionDialog(deletion: deletion, store: store, splitViewModel: splitViewModel))
    }
}

private struct RepromptGateView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let deletion: PermanentDeletion

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ItemDetailHeader(
                store: store,
                splitViewModel: splitViewModel,
                item: item,
                deletion: deletion
            )

            if item.cipherType == .sshKey {
                SshKeyDetailSection(store: store, splitViewModel: splitViewModel, item: item, includesPrivateKey: false)
            }

            RepromptForm(store: store, splitViewModel: splitViewModel)
        }
        .padding(24)
    }
}

struct RepromptForm: View {
    @Environment(\.vaultDetailAccess) private var access
    @Environment(\.vaultCopyContext) private var menu
    @State private var password = ""
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @FocusState private var isPasswordFocused: Bool

    var body: some View {
        GroupBox("Master Password Required") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SecureField("Master Password", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .romanOnlyInput()
                        .focused($isPasswordFocused)
                        .onSubmit(submit)
                        .disabled(splitViewModel.isVerifyingReprompt)
                    Button("Unlock", action: submit)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(splitViewModel.isVerifyingReprompt || password.isEmpty)
                    if let menu, let request = splitViewModel.presentation.handoff,
                       request.target == access?.target, request.requiresVerification {
                        Button("Cancel") {
                            guard splitViewModel.presentation.handoff == request else { return }
                            password = ""
                            menu.cancelHandoff(request)
                        }
                        .keyboardShortcut(.cancelAction)
                    }
                }
                if store.canVerifyWithBiometrics {
                    Button("Use Touch ID", systemImage: "touchid", action: submitBiometrics)
                        .disabled(splitViewModel.isVerifyingReprompt)
                }
                if let message = splitViewModel.repromptErrorMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(6)
        }
        .onAppear {
            isPasswordFocused = true
        }
        .onChange(of: splitViewModel.presentation.handoff) { _, request in
            if let request, request.target == access?.target, request.requiresVerification {
                isPasswordFocused = true
            }
        }
    }

    private func submit() {
        let request = splitViewModel.presentation.handoff
        guard request == nil || request?.target == access?.target else { return }
        Task {
            guard access?.isCurrent == true, !splitViewModel.isVerifyingReprompt,
                  request == splitViewModel.presentation.handoff,
                  let item = splitViewModel.selectedItem(in: store)
            else { return }
            splitViewModel.repromptPassword = password
            password = ""
            let verified = await splitViewModel.submitRepromptPassword(for: item, store: store)
            if let request { menu?.finishHandoff(request, verified: verified) }
        }
    }

    private func submitBiometrics() {
        let request = splitViewModel.presentation.handoff
        guard request == nil || request?.target == access?.target else { return }
        Task {
            guard access?.isCurrent == true, !splitViewModel.isVerifyingReprompt,
                  request == splitViewModel.presentation.handoff,
                  let item = splitViewModel.selectedItem(in: store) else { return }
            let verified = await splitViewModel.submitRepromptBiometrics(for: item, store: store)
            if let request { menu?.finishHandoff(request, verified: verified) }
        }
    }
}

struct ItemDetailHeader: View {
    @Environment(\.vaultDetailAccess) private var access
    @Environment(\.vaultCopyContext) private var menu
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let deletion: PermanentDeletion

    private var isInTrash: Bool {
        item.deletedDate != nil
    }

    private var folderName: String? {
        guard let folderId = item.folderId else {
            return nil
        }
        return store.folderChoice(id: folderId)?.title
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VaultItemIcon(store: store, item: item)
                .font(.title)
                .foregroundStyle(.tint)
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(item.name)
                    .font(.title.weight(.semibold))
                    .textSelection(.enabled)
                    .modifier(DetailFieldMenu(command: nil, field: item.cipherType == .secureNote ? .title : nil))

                HStack(spacing: 8) {
                    Text(typeBadgeTitle)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(.tint)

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
            }

            Spacer()

            HStack(spacing: 8) {
                if !isInTrash {
                    Button {
                        Task {
                            guard access?.isCurrent == true else { return }
                            await splitViewModel.toggleFavorite(item, store: store)
                        }
                    } label: {
                        Image(systemName: item.favorite ? "star.fill" : "star")
                            .foregroundStyle(item.favorite ? .yellow : .secondary)
                    }
                    .help(item.favorite ? "Remove from Favorites" : "Add to Favorites")

                    Button("Edit") {
                        guard access?.canReadFields == true else { return }
                        splitViewModel.beginEditing(item, store: store)
                    }
                    .disabled(access?.canReadFields != true)

                    Button(role: .destructive) {
                        guard access?.isCurrent == true else { return }
                        splitViewModel.requestTrash(item, from: .detail, store: store)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .help("Move to Trash")
                } else {
                    Button("Restore") {
                        Task {
                            guard access?.isCurrent == true else { return }
                            await splitViewModel.restore(id: item.id, store: store)
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Delete Permanently", role: .destructive) {
                        guard let access, access.canDeletePermanently else { return }
                        if let menu {
                            guard let target = menu.target(id: item.id), target.version == access.target.version else { return }
                            menu.perform(.delete, on: target)
                        } else {
                            deletion.stage(item, in: store, detail: access)
                        }
                    }
                    .disabled(access?.canDeletePermanently != true)
                }
            }
        }
    }

    private var typeBadgeTitle: String {
        ApiCredentialPresentation.typeTitle(of: item)
    }
}

private struct RevealedItemDetailView: View {
    @Environment(\.vaultDetailAccess) private var access
    @Environment(\.vaultCopyContext) private var menu
    @State private var historyID = UUID()
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let deletion: PermanentDeletion
    @State private var environmentNote: EnvironmentNote?

    private var isInTrash: Bool {
        item.deletedDate != nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            detail
                .onAppear {
                    guard let menu, menu.store === store, menu.model === splitViewModel,
                          let access, access.canReadFields, !item.passwordHistory.isEmpty else { return }
                    let id = historyID
                    menu.state.passwordHistory = .init(id: id, target: access.target) {
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
                .onDisappear {
                    guard let menu, menu.state.passwordHistory?.id == historyID else { return }
                    menu.state.passwordHistory = nil
                    historyID = UUID()
                }
        }
    }

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ItemDetailHeader(
                    store: store,
                    splitViewModel: splitViewModel,
                    item: item,
                    deletion: deletion
                )

                switch item.cipherType {
                case .login where item.isApiCredential:
                    ApiCredentialDetailSection(store: store, splitViewModel: splitViewModel, item: item)
                case .login:
                    if let login = item.login {
                        LoginDetailSection(
                            store: store,
                            splitViewModel: splitViewModel,
                            item: item,
                            login: login,
                            isInTrash: isInTrash
                        )
                    }
                case .card:
                    if let card = item.card {
                        CardDetailSection(store: store, splitViewModel: splitViewModel, item: item, card: card)
                    }
                case .identity:
                    if let identity = item.identity {
                        IdentityDetailSection(store: store, splitViewModel: splitViewModel, item: item, identity: identity)
                    }
                case .sshKey:
                    SshKeyDetailSection(store: store, splitViewModel: splitViewModel, item: item, includesPrivateKey: true)
                case .secureNote, .other:
                    EmptyView()
                }

                if !ApiCredentialPresentation.detailFields(of: item).isEmpty {
                    customFieldsSection
                }

                switch ItemNotesContent.make(
                    for: access, store: store, model: splitViewModel, retaining: environmentNote
                ) {
                case .environment(let note):
                    EnvironmentNoteSection(note: note)
                        .id(ObjectIdentifier(note))
                        .onAppear { environmentNote = note }
                        .onDisappear {
                            note.invalidate()
                            if environmentNote === note {
                                environmentNote = nil
                            }
                        }
                case .plain(let notes):
                    GroupBox("Notes") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(notes)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .modifier(DetailFieldMenu(command: nil, field: item.cipherType == .secureNote ? .note : nil))
                            HStack {
                                Spacer()
                                CopyButton {
                                    _ = splitViewModel.copySecret(notes, of: item, store: store)
                                }
                            }
                        }
                        .padding(6)
                    }
                case nil:
                    EmptyView()
                }

                if !item.passwordHistory.isEmpty {
                    passwordHistorySection
                        .id(historyID)
                }

                metadataSection
            }
            .padding(24)
        }
    }

    private var customFieldsSection: some View {
        GroupBox("Custom Fields") {
            VStack(spacing: 10) {
                ForEach(Array(ApiCredentialPresentation.detailFields(of: item).enumerated()), id: \.offset) { index, field in
                    DetailFieldRow(
                        label: field.name ?? "Field",
                        value: field.value ?? "",
                        isSecret: field.fieldType == .hidden,
                        largeTypeFieldId: field.fieldType == .hidden ? "field-\(index)" : nil,
                        onCopy: { value in
                            _ = splitViewModel.copySecret(value, of: item, store: store)
                        }
                    )
                }
            }
            .padding(6)
        }
    }

    private var passwordHistorySection: some View {
        GroupBox("Password History (\(item.passwordHistory.count))") {
            VStack(spacing: 8) {
                ForEach(Array(item.passwordHistory.enumerated()), id: \.offset) { _, entry in
                    DetailFieldRow(
                        label: entry.lastUsedDate ?? "Previous password",
                        value: entry.password ?? "",
                        isSecret: true,
                        isHistory: true,
                        onCopy: { value in
                            _ = splitViewModel.copySecret(value, of: item, store: store)
                        }
                    )
                }
            }
            .padding(6)
        }
    }

    private var metadataSection: some View {
        GroupBox("Details") {
            VStack(alignment: .leading, spacing: 6) {
                if let revisionDate = item.revisionDate {
                    LabeledContent("Updated", value: vaultDateDisplayText(revisionDate))
                }
                if let creationDate = item.creationDate {
                    LabeledContent("Created", value: vaultDateDisplayText(creationDate))
                }
                if let deletedDate = item.deletedDate {
                    LabeledContent("Deleted", value: deletedDate)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }
}

private struct LoginDetailSection: View {
    @Environment(\.vaultDetailAccess) private var access
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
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

    var body: some View {
        GroupBox("Credentials") {
            VStack(spacing: 10) {
                if let username = login.username, !username.isEmpty {
                    DetailFieldRow(
                        label: "Username",
                        value: username,
                        isSecret: false,
                        copyField: .username,
                        onCopy: { value in
                            _ = splitViewModel.copySecret(value, of: item, store: store)
                        }
                    )
                }

                if let password = login.password, !password.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        DetailFieldRow(
                            label: "Password",
                            value: password,
                            isSecret: true,
                            monospace: true,
                            largeTypeFieldId: "password",
                            copyField: .password,
                            onCopy: { value in
                                _ = splitViewModel.copySecret(value, of: item, store: store)
                            }
                        )
                        if let weakStrength = WeakPasswordDisclosure.strength(for: password) {
                            HStack {
                                Spacer()
                                StrengthBadge(strength: weakStrength)
                            }
                        }
                    }
                }

                if let totp = login.totp?.trimmingCharacters(in: .whitespacesAndNewlines), !totp.isEmpty {
                    Divider()
                    TotpCodeView(store: store, splitViewModel: splitViewModel, item: item)
                }
            }
            .padding(6)
        }

        if !login.fido2Credentials.isEmpty {
            GroupBox("Passkeys (\(login.fido2Credentials.count))") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(login.fido2Credentials.enumerated()), id: \.offset) { index, passkey in
                        if index > 0 {
                            Divider()
                        }
                        PasskeyDetailRow(
                            passkey: passkey,
                            canDelete: !isInTrash,
                            onDelete: {
                                guard access?.canReadFields == true else { return }
                                pendingDeletePasskeyIndex = index
                            }
                        )
                    }
                }
                .padding(6)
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
            GroupBox("Websites") {
                VStack(spacing: 8) {
                    ForEach(Array(login.uris.enumerated()), id: \.offset) { _, entry in
                        if let uri = entry.uri, !uri.isEmpty {
                            HStack {
                                Text(uri)
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                Spacer()
                                if let parsed = URL(string: uri), parsed.scheme != nil {
                                    Link(destination: parsed) {
                                        Image(systemName: "arrow.up.right.square")
                                    }
                                    .help("Open URL")
                                }
                                CopyButton {
                                    _ = splitViewModel.copySecret(uri, of: item, store: store)
                                }
                            }
                        }
                    }
                }
                .padding(6)
            }
        }
    }
}

private struct ApiCredentialDetailSection: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem

    var body: some View {
        let rows = ApiCredentialPresentation.rows(for: item)
        if !rows.isEmpty {
            GroupBox("API Credential") {
                VStack(spacing: 10) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 4) {
                            if row.isEndpoint {
                                EndpointRow(store: store, splitViewModel: splitViewModel, item: item, uri: row.value)
                            } else {
                                DetailFieldRow(
                                    label: row.title,
                                    value: row.value,
                                    isSecret: row.isSecret,
                                    monospace: row.isSecret,
                                    largeTypeFieldId: row.isSecret ? "password" : nil,
                                    copyField: VaultCopyField(rawValue: row.title),
                                    onCopy: { value in
                                        _ = splitViewModel.copySecret(value, of: item, store: store)
                                    }
                                )
                            }
                            if let note = row.note {
                                Text(note)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .padding(6)
            }
        }
    }
}

private struct EndpointRow: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let uri: String

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Endpoint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(uri)
                    .textSelection(.enabled)
                    .lineLimit(1)
            }
            Spacer()
            if let parsed = URL(string: uri), parsed.scheme != nil {
                Link(destination: parsed) {
                    Image(systemName: "arrow.up.right.square")
                }
                .help("Open URL")
            }
            CopyButton {
                _ = splitViewModel.copySecret(uri, of: item, store: store)
            }
        }
    }
}

private struct PasskeyDetailRow: View {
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
                .help("Delete Passkey")
            }
        }
    }
}

private struct CardDetailSection: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let card: FfiVaultCard

    var body: some View {
        GroupBox("Card") {
            VStack(spacing: 10) {
                if let name = card.cardholderName, !name.isEmpty {
                    DetailFieldRow(label: "Cardholder", value: name, isSecret: false, copyField: .cardholder) {
                        _ = splitViewModel.copySecret($0, of: item, store: store)
                    }
                }
                if let brand = card.brand, !brand.isEmpty {
                    DetailFieldRow(label: "Brand", value: brand, isSecret: false) {
                        _ = splitViewModel.copySecret($0, of: item, store: store)
                    }
                }
                if let number = card.number, !number.isEmpty {
                    DetailFieldRow(
                        label: "Number",
                        value: number,
                        isSecret: true,
                        monospace: true,
                        largeTypeFieldId: "card-number",
                        copyField: .cardNumber
                    ) {
                        _ = splitViewModel.copySecret($0, of: item, store: store)
                    }
                }
                let expiration = [card.expMonth, card.expYear].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
                if !expiration.isEmpty {
                    DetailFieldRow(label: "Expiration", value: expiration, isSecret: false) {
                        _ = splitViewModel.copySecret($0, of: item, store: store)
                    }
                }
                if let code = card.code, !code.isEmpty {
                    DetailFieldRow(
                        label: "Security Code",
                        value: code,
                        isSecret: true,
                        monospace: true,
                        largeTypeFieldId: "card-code",
                        copyField: .securityCode
                    ) {
                        _ = splitViewModel.copySecret($0, of: item, store: store)
                    }
                }
            }
            .padding(6)
        }
    }
}

private struct IdentityDetailSection: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let identity: FfiVaultIdentity

    var body: some View {
        GroupBox("Identity") {
            VStack(spacing: 10) {
                let rows: [(String, String?, Bool, VaultCopyField?)] = [
                    ("Title", identity.title, false, nil),
                    ("First Name", identity.firstName, false, .name),
                    ("Middle Name", identity.middleName, false, .name),
                    ("Last Name", identity.lastName, false, .name),
                    ("Username", identity.username, false, nil),
                    ("Company", identity.company, false, nil),
                    ("Email", identity.email, false, .email),
                    ("Phone", identity.phone, false, nil),
                    ("Address 1", identity.address1, false, nil),
                    ("Address 2", identity.address2, false, nil),
                    ("Address 3", identity.address3, false, nil),
                    ("City", identity.city, false, nil),
                    ("State", identity.state, false, nil),
                    ("Postal Code", identity.postalCode, false, nil),
                    ("Country", identity.country, false, nil),
                    ("SSN", identity.ssn, true, nil),
                    ("Passport Number", identity.passportNumber, true, nil),
                    ("License Number", identity.licenseNumber, true, nil),
                ]
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    if let value = row.1, !value.isEmpty {
                        DetailFieldRow(
                            label: row.0,
                            value: value,
                            isSecret: row.2,
                            monospace: row.2,
                            copyField: row.3
                        ) { copied in
                            _ = splitViewModel.copySecret(copied, of: item, store: store)
                        }
                    }
                }
            }
            .padding(6)
        }
    }
}

private struct SshKeyDetailSection: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem
    let includesPrivateKey: Bool

    var body: some View {
        GroupBox("SSH Key") {
            VStack(spacing: 10) {
                if includesPrivateKey {
                    SshPrivateKeyRow(store: store, splitViewModel: splitViewModel, item: item)
                }
                if let publicKey = item.sshKey?.publicKey, !publicKey.isEmpty {
                    DetailFieldRow(
                        label: "Public Key", value: publicKey, isSecret: false, monospace: true,
                        copyField: .publicKey
                    ) { _ in
                        _ = splitViewModel.copySshPublicKey(of: item, store: store)
                    }
                }
                if let fingerprint = item.sshKey?.keyFingerprint, !fingerprint.isEmpty {
                    DetailFieldRow(
                        label: "Fingerprint", value: fingerprint, isSecret: false, monospace: true,
                        copyField: .fingerprint
                    ) { _ in
                        _ = splitViewModel.copySshFingerprint(of: item, store: store)
                    }
                }
            }
            .padding(6)
        }
    }
}

private struct SshPrivateKeyRow: View {
    @Environment(\.vaultDetailAccess) private var access
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem

    var body: some View {
        let revealed = access.flatMap { splitViewModel.revealedSshPrivateKey(for: $0.target, store: store) }
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Private Key")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(revealed ?? "••••••••••••")
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }

            Spacer()

            Button {
                guard let access, access.canToggleInline else { return }
                if revealed != nil {
                    splitViewModel.hideSshPrivateKey()
                } else {
                    let session = splitViewModel.inlineRevealSession
                    Task {
                        guard session == splitViewModel.inlineRevealSession, access.canToggleInline else { return }
                        await splitViewModel.revealSshPrivateKey(of: item, store: store)
                    }
                }
            } label: {
                Image(systemName: revealed != nil ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(revealed != nil ? "Hide" : "Reveal")

            CopyButton {
                Task {
                    guard access?.canReadFields == true else { return }
                    await splitViewModel.copySshPrivateKey(of: item, store: store)
                }
            }
        }
    }
}

private struct TotpCodeView: View {
    @Environment(\.vaultDetailAccess) private var access
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    let item: FfiVaultItem

    var body: some View {
        let command = LargeTypeRowMenu("totp", access: access)
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let timestamp = UInt64(max(0, context.date.timeIntervalSince1970))
            if access?.canReadFields == true, let totp = try? store.totpCode(for: item, timestampSecs: timestamp) {
                let progress = totp.periodSeconds > 0
                    ? Double(totp.remainingSeconds) / Double(totp.periodSeconds)
                    : 0
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Verification Code (TOTP)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(formatTotp(totp.code))
                            .font(.system(.title2, design: .monospaced).weight(.semibold))
                            .textSelection(.enabled)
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

                    command?.button

                    CopyButton(field: .totp) {
                        splitViewModel.copyTotp(of: item, store: store, timestampSecs: timestamp)
                    }
                }
                .modifier(DetailFieldMenu(command: command, field: .totp))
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

private struct DetailFieldMenu: ViewModifier {
    @Environment(\.vaultDetailAccess) private var access
    @Environment(\.vaultCopyContext) private var menu
    let command: LargeTypeRowMenu?
    let field: VaultCopyField?

    private var copy: VaultFieldCopy? {
        guard let access, let field else { return nil }
        return menu?.fieldCopy(field, access: access)
    }

    func body(content: Content) -> some View {
        let copy = self.copy
        if command != nil || copy != nil {
            content
                .contentShape(Rectangle())
                .accessibilityActions {
                    if let command {
                        Button(LargeTypeRowMenu.title, action: command.perform)
                    }
                    if let copy {
                        Button(copy.field.command, action: copy.perform)
                    }
                }
                .overlay {
                    FieldMenuOverlay(command: command, copy: copy)
                        .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

private struct FieldMenuOverlay: NSViewRepresentable {
    typealias Target = LargeTypeRowMenu.Target
    let command: LargeTypeRowMenu?
    let copy: VaultFieldCopy?

    func makeNSView(context: Context) -> Target {
        Target()
    }

    func updateNSView(_ nsView: Target, context: Context) {
        nsView.command = command
        nsView.fieldCopy = copy
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Target, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let height = proposal.height, height.isFinite else {
            return nil
        }
        return CGSize(width: width, height: height)
    }
}

@MainActor
struct LargeTypeRowMenu {
    static let title = VaultPresentationAction.largeType.title()
    private let fieldId: String
    private let access: VaultDetailAccess
    let perform: () -> Void

    init?(_ fieldId: String?, access: VaultDetailAccess?) {
        guard let fieldId, let access, let action = access.largeTypeAction(fieldId) else { return nil }
        self.fieldId = fieldId
        self.access = access
        perform = action
    }

    var button: some View {
        Button(action: perform) {
            Image(systemName: "textformat.size")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Self.title)
        .help(tooltip(in: NSApplication.shared.mainMenu))
    }

    func tooltip(in mainMenu: NSMenu?) -> String {
        guard access.defaultPresentation?.current.id == fieldId else { return Self.title }
        return Self.tooltip(for: Self.title, in: mainMenu)
    }

    static func tooltip(for title: String, in mainMenu: NSMenu?) -> String {
        guard let (key, flags) = VaultPresentationAction.binding(for: title, in: mainMenu) else { return title }
        var shortcut = ""
        if flags.contains(.control) { shortcut += "⌃" }
        if flags.contains(.option) { shortcut += "⌥" }
        if flags.contains(.shift) { shortcut += "⇧" }
        if flags.contains(.command) { shortcut += "⌘" }
        return "\(title) (\(shortcut)\(key.uppercased()))"
    }

    final class Target: NSView {
        var command: LargeTypeRowMenu?
        var fieldCopy: VaultFieldCopy?

        static func accepts(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
            type == .rightMouseDown || (type == .leftMouseDown && modifiers.contains(.control))
        }

        private func accepts(_ event: NSEvent) -> Bool {
            Self.accepts(event.type, modifiers: event.modifierFlags)
                && (command != nil || fieldCopy != nil)
                && VaultCopyFocus.allows(window?.firstResponder)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let window, let event = window.currentEvent, event.window === window, accepts(event) else {
                return nil
            }
            return super.hitTest(point)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard accepts(event) else { return nil }
            let menu = NSMenu()
            if let command {
                let item = menu.addItem(
                    withTitle: LargeTypeRowMenu.title, action: #selector(showInLargeType(_:)), keyEquivalent: ""
                )
                item.target = self
                item.representedObject = command
            }
            if let copy = fieldCopy {
                let item = menu.addItem(withTitle: copy.field.command, action: #selector(copyField(_:)), keyEquivalent: "")
                item.target = self
                item.toolTip = copy.field.hint
                item.representedObject = copy
            }
            return menu
        }

        @objc private func copyField(_ sender: NSMenuItem) {
            (sender.representedObject as? VaultFieldCopy)?.perform()
        }

        @objc private func showInLargeType(_ sender: NSMenuItem) {
            (sender.representedObject as? LargeTypeRowMenu)?.perform()
        }
    }
}

private struct DetailFieldRow: View {
    @Environment(\.vaultDetailAccess) private var access
    let label: String
    let value: String
    let isSecret: Bool
    var isHistory = false
    var monospace: Bool = false
    var largeTypeFieldId: String?
    var copyField: VaultCopyField?
    let onCopy: (String) -> Void
    @State private var secondaryReveal: VaultDetailAccess.InlineReveal?

    private var isPrimary: Bool {
        copyField == .password || copyField == .credential || copyField == .cardNumber
    }

    private var isRevealed: Bool {
        isPrimary ? access?.primaryVisible == true : access?.secondaryVisible(secondaryReveal) == true
    }

    var body: some View {
        let command = LargeTypeRowMenu(largeTypeFieldId, access: access)
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if isHistory {
                    NativeLabel(text: label, style: .caption1, weight: .semibold, secondary: true, wraps: true)
                } else {
                    Text(label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text(displayValue)
                    .font(monospace ? .system(.body, design: .monospaced) : .body)
                    .textSelection(.enabled)
            }

            Spacer()

            command?.button

            if isSecret {
                let title = VaultPresentationAction.reveal.title(visible: isRevealed)
                Button {
                    guard let access else { return }
                    if isPrimary {
                        access.togglePrimary()
                    } else {
                        access.toggleSecondary(&secondaryReveal)
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isPrimary ? "\(title) \(label)" : title)
                .help(isPrimary ? LargeTypeRowMenu.tooltip(for: title, in: NSApp.mainMenu) : title)
            }

            CopyButton(field: copyField == .name ? nil : copyField) {
                onCopy(value)
            }
        }
        .modifier(DetailFieldMenu(command: command, field: copyField))
    }

    private var displayValue: String {
        if access?.isCurrent == true, !isSecret || (isRevealed && access?.canReadFields == true) {
            return value
        }
        return "••••••••••••"
    }
}

private struct CopyButton: View {
    @Environment(\.vaultDetailAccess) private var access
    var field: VaultCopyField?
    let action: () -> Void
    @State private var didCopy = false

    var body: some View {
        Button {
            guard access?.isCurrent == true else { return }
            action()
            didCopy = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                didCopy = false
            }
        } label: {
            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                .foregroundStyle(didCopy ? .green : .secondary)
        }
        .buttonStyle(.borderless)
        .help(field?.hint ?? "Copy (Concealed)")
    }
}
