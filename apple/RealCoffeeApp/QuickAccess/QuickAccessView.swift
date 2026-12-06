import RealCoffeeKit
import SwiftUI

struct QuickAccessView: View {
    @Bindable var store: VaultStore
    @Bindable var viewModel: QuickAccessViewModel
    @FocusState private var focusedField: FocusTarget?
    @State private var pendingFocus: FocusTarget?

    private enum FocusTarget: Hashable {
        case search
        case password
    }

    var body: some View {
        VStack(spacing: 0) {
            switch store.status {
            case .unlocked:
                unlockedContent
            case .locked:
                lockedContent
            case .signedOut:
                signedOutContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .onChange(of: viewModel.searchFocusRequestToken) { _, _ in
            requestFocus(.search)
        }
        .onChange(of: viewModel.passwordFocusRequestToken) { _, _ in
            requestFocus(.password)
        }
        .onChange(of: focusedField) { _, newField in
            let swapTarget = pendingFocus
            pendingFocus = nil
            if newField == nil, let swapTarget {
                applyFocus(swapTarget)
            }
        }
        .onChange(of: store.status) { _, newStatus in
            if newStatus == .unlocked {
                requestFocus(.search)
            } else if newStatus == .locked {
                requestFocus(.password)
            }
        }
    }

    private func requestFocus(_ target: FocusTarget) {
        if focusedField != target {
            pendingFocus = target
        }
        applyFocus(target)
    }

    private func applyFocus(_ target: FocusTarget) {
        Task { @MainActor in
            guard canFocus(target) else {
                if pendingFocus == target {
                    pendingFocus = nil
                }
                return
            }
            focusedField = target
        }
    }

    private func canFocus(_ target: FocusTarget) -> Bool {
        switch target {
        case .search:
            return store.status == .unlocked && viewModel.pendingReprompt == nil
        case .password:
            return store.status == .locked || viewModel.pendingReprompt != nil
        }
    }

    private var searchTextBinding: Binding<String> {
        Binding(
            get: { viewModel.searchQuery },
            set: { viewModel.updateSearchQuery($0, in: store) }
        )
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)

            TextField("Search vault items...", text: searchTextBinding)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($focusedField, equals: .search)
                .onAppear {
                    requestFocus(.search)
                }

            if !viewModel.searchQuery.isEmpty {
                Button {
                    viewModel.updateSearchQuery("", in: store)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var unlockedContent: some View {
        let items = viewModel.searchResults(in: store)
        return VStack(spacing: 0) {
            if let reprompt = viewModel.pendingReprompt {
                repromptBar(reprompt)
            } else {
                searchBar
            }

            Divider()

            if items.isEmpty {
                ContentUnavailableView(
                    viewModel.searchQuery.isEmpty ? "Vault Empty" : "No Matches",
                    systemImage: viewModel.searchQuery.isEmpty ? "tray" : "magnifyingglass",
                    description: Text(
                        viewModel.searchQuery.isEmpty
                            ? "Add items in the main window."
                            : "Try a different search query."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(items, id: \.id) { item in
                                QuickAccessResultRow(
                                    item: item,
                                    isSelected: item.id == viewModel.selectedItemId,
                                    isApiKey: store.isApiKeyNote(item),
                                    maskedApiKeyPreview: store.extractApiKeyNote(item)?.fields.first(where: \.isSecret)?.maskedValue,
                                    hasTotp: viewModel.hasTotp(item)
                                )
                                .id(item.id)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    viewModel.selectedItemId = item.id
                                    _ = viewModel.performPrimaryAction(store: store)
                                }
                                .onTapGesture {
                                    viewModel.selectedItemId = item.id
                                }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: viewModel.selectedItemId) { _, newId in
                        if let newId {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(newId, anchor: .center)
                            }
                        }
                    }
                }
            }

            if let toast = viewModel.toastMessage {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.tint)
                    Text(toast)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.08))
            }

            Divider()

            shortcutFooter(selectedItem: viewModel.selectedItem(in: store))
        }
    }

    private func repromptBar(_ reprompt: QuickAccessRepromptRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.tint)
                Text(reprompt.itemName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                SecureField("Master password", text: $viewModel.repromptPassword)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .password)
                    .onAppear {
                        requestFocus(.password)
                    }
                    .onSubmit {
                        Task {
                            _ = await viewModel.submitRepromptPassword(store: store)
                        }
                    }
                Button {
                    Task {
                        _ = await viewModel.submitRepromptPassword(store: store)
                    }
                } label: {
                    if viewModel.isVerifyingReprompt {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Copy")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isVerifyingReprompt)
            }
            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func shortcutFooter(selectedItem: FfiVaultItem?) -> some View {
        HStack(spacing: 12) {
            ShortcutHintButton(keys: "↩", label: "Copy") {
                _ = viewModel.performPrimaryAction(store: store)
            }
            .disabled(selectedItem == nil)

            ShortcutHintButton(keys: "⌘1", label: "User") {
                _ = viewModel.copyUsernameOrLabel(store: store)
            }
            .disabled(selectedItem == nil)

            ShortcutHintButton(keys: "⌘2", label: "Secret") {
                _ = viewModel.copyPrimarySecret(store: store)
            }
            .disabled(selectedItem == nil)

            ShortcutHintButton(keys: "⌘3", label: "TOTP") {
                _ = viewModel.copyTotp(store: store)
            }
            .disabled(selectedItem == nil || !viewModel.hasTotp(selectedItem!))

            Spacer()

            ShortcutHintButton(keys: "⌘O", label: "Open") {
                _ = viewModel.openSelectedInMainWindow(store: store)
            }

            ShortcutHintButton(keys: "⎋", label: "Close") {
                viewModel.dismiss()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar.opacity(0.45))
    }

    private var lockedContent: some View {
        VStack(spacing: 18) {
            Spacer()

            VStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.tint)
                Text("Unlock Real Coffee")
                    .font(.title3.weight(.semibold))
                if let email = store.email {
                    Text(email)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 10) {
                if store.canUnlockWithBiometrics {
                    Button {
                        Task {
                            await viewModel.unlockWithBiometrics(store: store)
                        }
                    } label: {
                        Label("Unlock with Touch ID", systemImage: "touchid")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(viewModel.isUnlocking)
                }

                HStack(spacing: 8) {
                    SecureField("Master password", text: $viewModel.unlockPassword)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .password)
                        .onSubmit {
                            Task {
                                await viewModel.unlockWithPassword(store: store)
                            }
                        }

                    Button {
                        Task {
                            await viewModel.unlockWithPassword(store: store)
                        }
                    } label: {
                        if viewModel.isUnlocking {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Unlock")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.isUnlocking)
                }

                if let errorMessage = viewModel.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(width: 320)

            Spacer()

            Divider()

            HStack {
                ShortcutHintButton(keys: "⌘O", label: "Open Main Window") {
                    viewModel.openMainWindowOnly()
                }
                Spacer()
                ShortcutHintButton(keys: "⎋", label: "Close") {
                    viewModel.dismiss()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
    }

    private var signedOutContent: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("Not Signed In")
                .font(.title3.weight(.semibold))
            Text("Open the main window to sign in to your Vaultwarden account.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button("Open Real Coffee") {
                viewModel.openMainWindowOnly()
            }
            .buttonStyle(.borderedProminent)
            Spacer()
            Divider()
            HStack {
                Spacer()
                ShortcutHintButton(keys: "⎋", label: "Close") {
                    viewModel.dismiss()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
    }
}

private struct QuickAccessResultRow: View {
    let item: FfiVaultItem
    let isSelected: Bool
    let isApiKey: Bool
    let maskedApiKeyPreview: String?
    let hasTotp: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if item.favorite {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(isSelected ? .white.opacity(0.9) : .yellow)
                    }
                }
                if let subtitle = subtitleText {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if hasTotp {
                Label("TOTP", systemImage: "clock.badge.checkmark")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (isSelected ? Color.white.opacity(0.2) : Color.secondary.opacity(0.14)),
                        in: Capsule()
                    )
            } else if isApiKey {
                Text("API")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (isSelected ? Color.white.opacity(0.2) : Color.accentColor.opacity(0.14)),
                        in: Capsule()
                    )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor : Color.clear)
        )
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
            if let username = item.login?.username, !username.isEmpty {
                return username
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

private struct ShortcutHintButton: View {
    let keys: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(keys)
                    .font(.caption2.monospaced().weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
    }
}
