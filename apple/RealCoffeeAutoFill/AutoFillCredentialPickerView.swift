#if os(macOS)
import AppKit
#elseif os(iOS)
import LocalAuthentication
import UIKit
#endif
import RealCoffeeKit
import SwiftUI

struct AutoFillCredentialPickerView: View {
    @Bindable var viewModel: AutoFillViewModel
    let responder: any CredentialProviderExtensionResponding
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            contentBody
        }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 420, minHeight: 420, idealHeight: 480)
        #endif
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "cup.and.saucer.fill")
                .font(.title3)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 1) {
                Text("Real Coffee AutoFill")
                    .font(.headline)
                if let contextName = viewModel.primaryContextDisplayName {
                    Text(contextName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Button("Cancel") {
                viewModel.cancel(responder: responder)
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    @ViewBuilder
    private var contentBody: some View {
        switch viewModel.store.status {
        case .signedOut:
            signedOutView
        case .locked:
            lockedView
        case .unlocked:
            unlockedView
        }
    }

    private var signedOutView: some View {
        VStack(spacing: 16) {
            ContentUnavailableView(
                "Sign In Required",
                systemImage: "person.crop.circle.badge.exclamationmark",
                description: Text("Open Real Coffee and sign in to your vault to autofill passwords.")
            )
            Button("Close") {
                viewModel.cancel(responder: responder)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var lockedView: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.tint)
                Text("Vault Locked")
                    .font(.title2.weight(.semibold))
                if let email = viewModel.store.email {
                    Text(email)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                if viewModel.store.canUnlockWithBiometrics {
                    Button {
                        Task {
                            await viewModel.unlockWithBiometrics(responder: responder)
                        }
                    } label: {
                        Label(biometricButtonTitle, systemImage: biometricSystemImage)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(viewModel.isLoading)

                    Divider()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Master Password")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    SecureField("Enter master password", text: $viewModel.masterPassword)
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .onSubmit {
                            Task {
                                await viewModel.unlockWithPassword(responder: responder)
                            }
                        }
                }

                if let errorMessage = viewModel.errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Spacer()
                    Button {
                        Task {
                            await viewModel.unlockWithPassword(responder: responder)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if viewModel.isLoading {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text("Unlock")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.isLoading)
                    .keyboardShortcut(.defaultAction)
                }
            }
            #if os(macOS)
            .frame(width: 320)
            #else
            .frame(maxWidth: 380)
            #endif
            .padding(20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unlockedView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search logins", text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .focused($isSearchFocused)
                if !viewModel.searchQuery.isEmpty {
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(10)
            .background(searchBarBackground)

            Divider()

            credentialList

            Divider()

            HStack {
                Text(viewModel.store.autoCopyTotp ? "TOTP auto-copy enabled" : "TOTP auto-copy off")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(viewModel.activeLoginItems.count) logins")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        }
        .onAppear {
            #if os(macOS)
            isSearchFocused = true
            #endif
        }
    }

    @ViewBuilder
    private var credentialList: some View {
        let trimmedQuery = viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            let matched = viewModel.matchedItems
            let others = viewModel.otherItems
            if matched.isEmpty && others.isEmpty {
                ContentUnavailableView(
                    "No Logins",
                    systemImage: "person.badge.key",
                    description: Text("Add a login in Real Coffee to autofill here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !matched.isEmpty {
                        Section("Suggested") {
                            ForEach(matched, id: \.id) { item in
                                credentialRow(item)
                            }
                        }
                    }
                    if !others.isEmpty {
                        Section(matched.isEmpty ? "All Logins" : "Other Logins") {
                            ForEach(others, id: \.id) { item in
                                credentialRow(item)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        } else {
            let results = viewModel.searchResultItems
            if results.isEmpty {
                ContentUnavailableView(
                    "No Matches",
                    systemImage: "magnifyingglass",
                    description: Text("Try a different search term.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(results, id: \.id) { item in
                    credentialRow(item)
                }
                .listStyle(.inset)
            }
        }
    }

    private func credentialRow(_ item: FfiVaultItem) -> some View {
        Button {
            viewModel.select(item, responder: responder)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.key.fill")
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
                    if let subtitle = rowSubtitle(for: item) {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if hasTotp(item) {
                    Image(systemName: "clock.badge.checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        #if os(macOS)
                        .help("TOTP configured")
                        #else
                        .accessibilityLabel("TOTP configured")
                        #endif
                }

                Image(systemName: "arrow.right.circle")
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rowSubtitle(for item: FfiVaultItem) -> String? {
        if let username = item.login?.username, !username.isEmpty {
            return username
        }
        return item.login?.uris.first?.uri
    }

    private func hasTotp(_ item: FfiVaultItem) -> Bool {
        guard let totp = item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !totp.isEmpty
    }

    private var searchBarBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }

    private var biometricButtonTitle: String {
        #if os(iOS)
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        return context.biometryType == .touchID ? "Unlock with Touch ID" : "Unlock with Face ID"
        #else
        return "Unlock with Touch ID"
        #endif
    }

    private var biometricSystemImage: String {
        #if os(iOS)
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        return context.biometryType == .touchID ? "touchid" : "faceid"
        #else
        return "touchid"
        #endif
    }
}
