import RealCoffeeKit
import SwiftUI

struct iOSItemDetailContainerView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    let itemId: String
    @Environment(\.dismiss) private var dismiss

    private var currentItem: FfiVaultItem? {
        store.items.first(where: { $0.id == itemId })
            ?? store.deletedItems.first(where: { $0.id == itemId })
    }

    var body: some View {
        Group {
            if let item = currentItem {
                iOSItemDetailView(
                    store: store,
                    splitViewModel: splitViewModel,
                    clipboardBanner: clipboardBanner,
                    item: item
                )
            } else {
                ContentUnavailableView(
                    "Item Unavailable",
                    systemImage: "questionmark.folder",
                    description: Text("This item was deleted or is no longer available.")
                )
            }
        }
        .onAppear {
            store.recordUserActivity()
        }
        .onChange(of: currentItem == nil) { _, missing in
            if missing {
                dismiss()
            }
        }
    }
}

struct iOSItemDetailView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    @State private var isConfirmingPermanentDelete = false
    @State private var isEditingStandardItem = false
    @State private var isEditingApiKey = false

    private var isInTrash: Bool {
        item.deletedDate != nil
    }

    private var folderName: String? {
        guard let folderId = item.folderId else {
            return nil
        }
        return store.folders.first(where: { $0.id == folderId })?.name
    }

    private var typeBadgeTitle: String {
        if store.isApiKeyNote(item) {
            return "API Key"
        }
        switch item.cipherType {
        case .login: return "Login"
        case .secureNote: return "Secure Note"
        case .card: return "Card"
        case .identity: return "Identity"
        case .sshKey: return "SSH Key"
        case .other(let code): return "Type \(code)"
        }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.name)
                        .font(.title2.weight(.semibold))
                        .textSelection(.enabled)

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
                .padding(.vertical, 4)
            }

            if let apiKeyNote = store.extractApiKeyNote(item) {
                iOSApiKeyDetailSections(
                    store: store,
                    clipboardBanner: clipboardBanner,
                    item: item,
                    apiKeyNote: apiKeyNote
                )
            }

            if let errorMessage = splitViewModel.errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            switch item.cipherType {
            case .login:
                if let login = item.login {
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
            case .secureNote, .sshKey, .other:
                EmptyView()
            }

            if !item.fields.isEmpty && !store.isApiKeyNote(item) {
                Section("Custom Fields") {
                    ForEach(Array(item.fields.enumerated()), id: \.offset) { _, field in
                        iOSDetailFieldRow(
                            label: field.name ?? "Field",
                            value: field.value ?? "",
                            isSecret: field.fieldType == .hidden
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
                    Text(notes)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        clipboardBanner.copySensitive(
                            notes,
                            label: "Notes",
                            forItemId: item.id,
                            store: store
                        )
                    } label: {
                        Label("Copy Notes", systemImage: "doc.on.doc")
                    }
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

            Section("Details") {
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

            Section {
                if isInTrash {
                    Button("Restore Item") {
                        Task {
                            await splitViewModel.restore(id: item.id, store: store)
                        }
                    }
                    Button("Delete Permanently", role: .destructive) {
                        isConfirmingPermanentDelete = true
                    }
                } else {
                    Button("Move to Trash", role: .destructive) {
                        Task {
                            await splitViewModel.softDelete(id: item.id, store: store)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !isInTrash {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await splitViewModel.toggleFavorite(item, store: store)
                        }
                    } label: {
                        Image(systemName: item.favorite ? "star.fill" : "star")
                            .foregroundStyle(item.favorite ? .yellow : .secondary)
                    }
                    .accessibilityLabel(item.favorite ? "Remove from Favorites" : "Add to Favorites")

                    Button("Edit") {
                        if store.isApiKeyNote(item) {
                            isEditingApiKey = true
                        } else {
                            isEditingStandardItem = true
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $isEditingStandardItem) {
            iOSItemEditorSheet(store: store, mode: .edit(item))
        }
        .sheet(isPresented: $isEditingApiKey) {
            iOSApiKeyEditorSheet(
                store: store,
                existingItem: item,
                extracted: store.extractApiKeyNote(item)
            )
        }
        .confirmationDialog(
            "Permanently delete \"\(item.name)\"?",
            isPresented: $isConfirmingPermanentDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Permanently", role: .destructive) {
                Task {
                    await splitViewModel.deletePermanently(id: item.id, store: store)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This item will be permanently removed and cannot be recovered.")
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
                        monospace: true
                    ) { value in
                        clipboardBanner.copySensitive(
                            value,
                            label: "Password",
                            forItemId: item.id,
                            store: store
                        )
                    }
                    StrengthBadge(strength: RealCoffeeCore.assessPassword(password).strength)
                }
            }

            if let totp = login.totp?.trimmingCharacters(in: .whitespacesAndNewlines), !totp.isEmpty {
                iOSTotpCodeRow(
                    store: store,
                    clipboardBanner: clipboardBanner,
                    item: item
                )
            }
        }

        if !login.fido2Credentials.isEmpty {
            Section("Passkeys (\(login.fido2Credentials.count))") {
                ForEach(Array(login.fido2Credentials.enumerated()), id: \.offset) { index, passkey in
                    iOSPasskeyDetailRow(
                        passkey: passkey,
                        canDelete: !isInTrash,
                        onDelete: {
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
                        HStack {
                            Text(uri)
                                .lineLimit(2)
                                .textSelection(.enabled)
                            Spacer()
                            if let parsed = URL(string: uri), parsed.scheme != nil {
                                Link(destination: parsed) {
                                    Image(systemName: "arrow.up.right.square")
                                }
                                .buttonStyle(.borderless)
                            }
                            iOSCopyButton {
                                clipboardBanner.copySensitive(
                                    uri,
                                    label: "URL",
                                    forItemId: item.id,
                                    store: store
                                )
                            }
                        }
                    }
                }
            }
        }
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

private struct iOSApiKeyDetailSections: View {
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let apiKeyNote: FfiApiKeyNote

    private var details: StructuredApiKeyDetails {
        StructuredApiKeyDetails.parse(from: item, extracted: apiKeyNote)
    }

    private var dotEnvText: String {
        StructuredApiKeyDetails.exportDotEnv(from: item, extracted: apiKeyNote)
    }

    var body: some View {
        Section("API Key") {
            if !details.provider.isEmpty {
                iOSDetailFieldRow(label: "provider", value: details.provider, isSecret: false) {
                    clipboardBanner.copySensitive($0, label: "Provider", forItemId: item.id, store: store)
                }
            }
            if !details.env.isEmpty {
                iOSDetailFieldRow(label: "env", value: details.env, isSecret: false) {
                    clipboardBanner.copySensitive($0, label: "Environment", forItemId: item.id, store: store)
                }
            }
            if !details.apiKey.isEmpty {
                iOSDetailFieldRow(label: "api_key", value: details.apiKey, isSecret: true, monospace: true) {
                    clipboardBanner.copySensitive($0, label: "API Key", forItemId: item.id, store: store)
                }
            }
            if !details.baseUrl.isEmpty {
                HStack(spacing: 10) {
                    iOSDetailFieldRow(label: "base_url", value: details.baseUrl, isSecret: false, monospace: true) {
                        clipboardBanner.copySensitive($0, label: "Base URL", forItemId: item.id, store: store)
                    }
                    if let parsed = URL(string: details.baseUrl), parsed.scheme != nil {
                        Link(destination: parsed) {
                            Image(systemName: "arrow.up.right.square")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            if !details.scopes.isEmpty {
                iOSDetailFieldRow(label: "scopes", value: details.scopes, isSecret: false) {
                    clipboardBanner.copySensitive($0, label: "Scopes", forItemId: item.id, store: store)
                }
            }
            if !details.expiresAt.isEmpty {
                iOSDetailFieldRow(label: "expires_at", value: details.expiresAt, isSecret: false) {
                    clipboardBanner.copySensitive($0, label: "Expiration", forItemId: item.id, store: store)
                }
            }

            if !details.apiKey.isEmpty {
                Button {
                    clipboardBanner.copySensitive(
                        details.apiKey,
                        label: "API Key",
                        forItemId: item.id,
                        store: store
                    )
                } label: {
                    Label("Copy Key", systemImage: "key.fill")
                }
            }

            if !dotEnvText.isEmpty {
                Button {
                    clipboardBanner.copySensitive(
                        dotEnvText,
                        label: ".env",
                        forItemId: item.id,
                        store: store
                    )
                } label: {
                    Label("Copy .env", systemImage: "doc.on.doc")
                }

                ShareLink(
                    item: dotEnvText,
                    subject: Text("\(item.name).env"),
                    preview: SharePreview("\(item.name).env")
                ) {
                    Label("Export .env", systemImage: "square.and.arrow.up")
                }
            }
        }

        if !details.extraFields.isEmpty {
            Section("Additional API Fields") {
                ForEach(Array(details.extraFields.enumerated()), id: \.offset) { _, field in
                    iOSDetailFieldRow(
                        label: field.name,
                        value: field.value,
                        isSecret: field.isSecret,
                        monospace: field.isSecret
                    ) { value in
                        clipboardBanner.copySensitive(
                            value,
                            label: field.name,
                            forItemId: item.id,
                            store: store
                        )
                    }
                }
            }
        }
    }
}

private struct iOSCardDetailSection: View {
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem
    let card: FfiVaultCard

    var body: some View {
        Section("Card") {
            if let name = card.cardholderName, !name.isEmpty {
                iOSDetailFieldRow(label: "Cardholder", value: name, isSecret: false) {
                    clipboardBanner.copySensitive($0, label: "Cardholder", forItemId: item.id, store: store)
                }
            }
            if let brand = card.brand, !brand.isEmpty {
                iOSDetailFieldRow(label: "Brand", value: brand, isSecret: false) {
                    clipboardBanner.copySensitive($0, label: "Brand", forItemId: item.id, store: store)
                }
            }
            if let number = card.number, !number.isEmpty {
                iOSDetailFieldRow(label: "Number", value: number, isSecret: true, monospace: true) {
                    clipboardBanner.copySensitive($0, label: "Card Number", forItemId: item.id, store: store)
                }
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
                iOSDetailFieldRow(label: "Security Code", value: code, isSecret: true, monospace: true) {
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
        Section("Identity") {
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
    @Bindable var store: VaultStore
    @Bindable var clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let timestamp = UInt64(max(0, context.date.timeIntervalSince1970))
            if let totp = try? store.totpCode(for: item, timestampSecs: timestamp) {
                let progress = totp.periodSeconds > 0
                    ? Double(totp.remainingSeconds) / Double(totp.periodSeconds)
                    : 0
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Verification Code (TOTP)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(formatTotp(totp.code))
                            .font(.system(.title3, design: .monospaced).weight(.semibold))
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

                    iOSCopyButton {
                        try? clipboardBanner.copyTotp(
                            for: item,
                            timestampSecs: timestamp,
                            store: store,
                            now: context.date
                        )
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

private struct iOSDetailFieldRow: View {
    let label: String
    let value: String
    let isSecret: Bool
    var monospace: Bool = false
    let onCopy: (String) -> Void
    @State private var isRevealed = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(displayValue)
                    .font(monospace ? .system(.body, design: .monospaced) : .body)
                    .textSelection(.enabled)
            }

            Spacer()

            if isSecret {
                Button {
                    isRevealed.toggle()
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isRevealed ? "Hide" : "Reveal")
            }

            iOSCopyButton {
                onCopy(value)
            }
        }
    }

    private var displayValue: String {
        if !isSecret || isRevealed {
            return value
        }
        return "••••••••••••"
    }
}

private struct iOSCopyButton: View {
    let action: () -> Void
    @State private var didCopy = false

    var body: some View {
        Button {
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
        .accessibilityLabel("Copy")
    }
}
