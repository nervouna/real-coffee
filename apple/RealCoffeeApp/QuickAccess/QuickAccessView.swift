import RealCoffeeKit
import SwiftUI

struct QuickAccessView: View {
    @Bindable var store: VaultStore
    @Bindable var viewModel: QuickAccessViewModel
    @FocusState private var focusedField: QuickAccessViewModel.InputField?
    @State private var pendingFocus: QuickAccessViewModel.InputTarget?

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.hasInvalidatedReprompt {
                let generation = viewModel.repromptGeneration
                Color.clear
                    .id(generation)
                    .onAppear {
                        guard generation == viewModel.repromptGeneration, viewModel.hasInvalidatedReprompt else { return }
                        pendingFocus = nil
                        focusedField = nil
                        viewModel.dismissInvalidatedReprompt(generation: generation)
                    }
            } else {
                switch store.status {
                case .unlocked:
                    unlockedContent
                case .locked:
                    lockedContent
                case .signedOut:
                    signedOutContent
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
            viewModel.isSearchFocused = newField == .search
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

    private func requestFocus(_ field: QuickAccessViewModel.InputField) {
        guard let target = viewModel.inputTarget(field, in: store) else { return }
        if focusedField != field {
            pendingFocus = target
        }
        applyFocus(target)
    }

    private func applyFocus(_ target: QuickAccessViewModel.InputTarget) {
        Task { @MainActor in
            guard viewModel.isCurrent(target, store: store) else {
                if pendingFocus == target {
                    pendingFocus = nil
                }
                return
            }
            focusedField = target.field
        }
    }

    private func searchBar(_ input: QuickAccessViewModel.InputTarget) -> some View {
        let text = Binding(
            get: { viewModel.isCurrent(input, store: store) ? viewModel.searchQuery : "" },
            set: { viewModel.updateSearchQuery($0, in: store, from: input) }
        )
        return HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)

            TextField("Search vault items...", text: text)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($focusedField, equals: .search)
                .onAppear {
                    guard viewModel.isCurrent(input, store: store) else { return }
                    requestFocus(.search)
                }

            if !viewModel.searchQuery.isEmpty {
                Button {
                    viewModel.updateSearchQuery("", in: store, from: input)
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
        let selected = viewModel.selectedItem(in: store, matching: items)
        let target = selected.flatMap { viewModel.rowTarget(for: $0.id, store: store) }
        return VStack(spacing: 0) {
            if let reprompt = viewModel.pendingReprompt {
                repromptBar(reprompt)
                    .id(viewModel.repromptGeneration)
            } else if let input = viewModel.inputTarget(.search, in: store) {
                searchBar(input)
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
                                let target = viewModel.rowTarget(for: item.id, store: store)
                                QuickAccessResultRow(
                                    item: item,
                                    isSelected: item.id == selected?.id,
                                    hasTotp: viewModel.hasTotp(item)
                                )
                                .id(item.id)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    if let target {
                                        viewModel.selectRow(target, store: store, performPrimary: true)
                                    }
                                }
                                .onTapGesture {
                                    if let target {
                                        viewModel.selectRow(target, store: store, performPrimary: false)
                                    }
                                }
                                .contextMenu {
                                    if let target {
                                        ForEach(viewModel.rowCopyFields(target, store: store), id: \.self) { field in
                                            Button(field.command) {
                                                viewModel.copyFromRow(field.shortcut, target: target, store: store)
                                            }
                                            .help(field.hint)
                                        }
                                        ForEach(viewModel.presentationActions(for: target, store: store), id: \.self) { action in
                                            Button(action.title()) {
                                                viewModel.present(action, target: target, store: store, clickedRow: true)
                                            }
                                            .help("\(action.title()) (\(action.keys))")
                                        }
                                        if let commandTarget = viewModel.commandTarget(in: store, row: target) {
                                            rowCommands(commandTarget)
                                        }
                                    }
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

            VStack(spacing: 6) {
                if viewModel.pendingReprompt == nil {
                    shortcutFooter(selectedItem: selected, target: target)
                    commandFooter(row: target)
                }
                presentationFooter(target)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .onChange(of: focusedField == .search ? target?.version : nil, initial: true) { _, version in
            if version != nil, let target {
                viewModel.selectImplicitResult(target, store: store)
            }
        }
    }

    private func repromptBar(_ reprompt: QuickAccessRepromptRequest) -> some View {
        let generation = viewModel.repromptGeneration
        let password = Binding(
            get: {
                guard viewModel.repromptGeneration == generation, viewModel.pendingReprompt != nil else { return "" }
                return viewModel.repromptPassword
            },
            set: { value in
                guard viewModel.repromptGeneration == generation, viewModel.pendingReprompt != nil else { return }
                viewModel.repromptPassword = value
            }
        )
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.tint)
                Text(reprompt.itemName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                SecureField("Master password", text: password)
                    .textFieldStyle(.roundedBorder)
                    .romanOnlyInput()
                    .focused($focusedField, equals: .password)
                    .onAppear {
                        guard generation == viewModel.repromptGeneration else { return }
                        requestFocus(.password)
                    }
                    .onSubmit {
                        Task {
                            guard generation == viewModel.repromptGeneration else { return }
                            _ = await viewModel.submitRepromptPassword(store: store)
                        }
                    }
                Button {
                    Task {
                        guard generation == viewModel.repromptGeneration else { return }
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
                if store.canVerifyWithBiometrics {
                    Button {
                        Task {
                            guard generation == viewModel.repromptGeneration else { return }
                            _ = await viewModel.submitRepromptBiometrics(store: store)
                        }
                    } label: {
                        Image(systemName: "touchid")
                    }
                    .help("Use Touch ID")
                    .accessibilityLabel("Use Touch ID")
                    .disabled(viewModel.isVerifyingReprompt)
                }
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

    private func rowCommands(_ target: QuickAccessViewModel.CommandTarget) -> some View {
        let website = viewModel.websiteAction(for: target, store: store)
        return ForEach([VaultWindowCommand.edit, .website, .openInMainWindow], id: \.self) { command in
            if viewModel.canPerform(command, target: target, store: store, clickedRow: true) {
                let title = command == .website ? website?.rawValue ?? command.title : command.title
                Button(title) {
                    viewModel.perform(command, target: target, store: store, clickedRow: true)
                }
                .help("\(title) (\(command.keys))")
                .accessibilityHint(command.accessibleKeys)
            }
        }
    }

    private func commandFooter(row: QuickAccessViewModel.RowTarget?) -> some View {
        let target = viewModel.commandTarget(in: store, row: row)
        let website = target.flatMap { viewModel.websiteAction(for: $0, store: store) }
        return HStack(spacing: 8) {
            commandHint(.website, label: website?.label ?? "Website", target: target, title: website?.rawValue)
            commandHint(.edit, label: "Edit", target: target)
            commandHint(.create, label: "New", target: target)
            commandHint(.generator, label: "Generator", target: target)
            Spacer()
            commandHint(.openInMainWindow, label: "Main Window", target: target)
        }
    }

    private func commandHint(
        _ command: VaultWindowCommand, label: String, target: QuickAccessViewModel.CommandTarget?, title: String? = nil
    ) -> some View {
        let title = title ?? command.title
        let enabled = target.map { viewModel.canPerform(command, target: $0, store: store) } ?? false
        return ShortcutHintButton(keys: command.keys, label: label) {
            guard let target else { return }
            viewModel.perform(command, target: target, store: store)
        }
        .disabled(!enabled)
        .help("\(title) (\(command.keys))")
        .accessibilityLabel(title)
        .accessibilityHint(command.accessibleKeys)
    }

    private func presentationFooter(_ target: QuickAccessViewModel.RowTarget?) -> some View {
        let session = store.sessionEpoch
        let request = viewModel.repromptGeneration
        return HStack(spacing: 8) {
            if let target {
                ForEach(viewModel.presentationActions(for: target, store: store), id: \.self) { action in
                    ShortcutHintButton(keys: action.keys, label: action.title()) {
                        viewModel.present(action, target: target, store: store)
                    }
                    .help("\(action.title()) (\(action.keys))")
                    .accessibilityLabel(action.title())
                    .accessibilityHint(action.keys)
                }
            }
            Spacer()
            if viewModel.pendingReprompt != nil {
                ShortcutHintButton(keys: "⎋", label: "Cancel") {
                    guard viewModel.isPresented(in: store), viewModel.repromptGeneration == request else { return }
                    viewModel.cancel()
                }
            }
            ShortcutHintButton(keys: "⌘L", label: "Lock Vault") {
                guard viewModel.isPresented(in: store), store.sessionEpoch == session,
                      viewModel.repromptGeneration == request, store.status == .unlocked else { return }
                store.lockFromPanel()
                viewModel.dismiss()
            }
        }
    }

    private func shortcutFooter(selectedItem: FfiVaultItem?, target: QuickAccessViewModel.RowTarget?) -> some View {
        let selection = viewModel.selectionGeneration
        let request = viewModel.repromptGeneration
        let available = target != nil && viewModel.pendingReprompt == nil
        let fields = selectedItem.map { VaultCopyField.quickAccessFields(for: $0) } ?? []
        let primary = fields.first { $0.shortcut == .primary }
        return HStack(spacing: 8) {
            ShortcutHintButton(keys: "↩", label: "Copy") {
                guard let target else { return }
                _ = viewModel.performPrimaryAction(store: store, target: target)
            }
            .disabled(!available || primary == nil)
            .help(primary.map { "\($0.command) and Close" } ?? "No primary field")
            .accessibilityLabel(primary?.command ?? "Copy Primary Field")
            .accessibilityHint("Return, then close Quick Access")

            ForEach(fields, id: \.self) { field in
                ShortcutHintButton(keys: field.shortcut.keys, label: field.label) {
                    guard let target else { return }
                    viewModel.copy(field.shortcut, store: store, target: target)
                }
                .disabled(!available)
                .help(field.hint)
                .accessibilityLabel(field.command)
            }

            Spacer()

            ShortcutHintButton(keys: "⎋", label: "Close") {
                guard viewModel.isPresented(in: store), selection == viewModel.selectionGeneration,
                      request == viewModel.repromptGeneration
                else { return }
                viewModel.dismiss()
            }
        }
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
                        .romanOnlyInput()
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
                commandHint(.openInMainWindow, label: "Open Main Window", target: viewModel.commandTarget(in: store))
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
            let target = viewModel.commandTarget(in: store)
            Button("Open Real Coffee (\(VaultWindowCommand.openInMainWindow.keys))") {
                guard let target else { return }
                viewModel.perform(.openInMainWindow, target: target, store: store)
            }
            .buttonStyle(.borderedProminent)
            .disabled(target == nil)
            .accessibilityLabel("Open Real Coffee")
            .accessibilityHint(VaultWindowCommand.openInMainWindow.accessibleKeys)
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
    let hasTotp: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                .frame(width: 26)

            VaultRowLabel(
                item: item,
                subtitle: subtitle,
                subtitleStyle: isSelected ? Color.white.opacity(0.85) : Color.secondary,
                favoriteColor: isSelected ? .white.opacity(0.9) : .yellow,
                titleSpacing: 5
            )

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
        switch item.cipherType {
        case .login: return "person.badge.key.fill"
        case .secureNote: return "note.text"
        case .card: return "creditcard.fill"
        case .identity: return "person.text.rectangle.fill"
        case .sshKey: return "terminal.fill"
        case .other: return "doc.fill"
        }
    }

    private var subtitle: String? {
        VaultItemSubtitle.text(for: item)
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
        .accessibilityLabel(label)
        .accessibilityHint(keys)
    }
}
