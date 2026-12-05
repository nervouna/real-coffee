import RealCoffeeKit
import SwiftUI

struct iOSSettingsView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @Bindable var clipboardBanner: ClipboardBannerController
    @State private var isConfirmingSignOut = false
    @State private var isSyncingAutoFill = false
    @State private var autoFillSyncMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Account") {
                    LabeledContent("Status", value: statusText)
                    if let email = store.email {
                        LabeledContent("Email", value: email)
                    }
                    if let baseUrl = store.baseUrl {
                        LabeledContent("Server", value: baseUrl)
                    }
                    if let name = store.profile?.name, !name.isEmpty {
                        LabeledContent("Name", value: name)
                    }
                    if let kdf = store.profile?.kdf {
                        LabeledContent("KDF", value: kdfDescription(kdf))
                    }
                    if let lastSync = store.lastSyncAt {
                        LabeledContent("Last Sync", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                    }

                    Button {
                        Task {
                            await splitViewModel.sync(store: store)
                        }
                    } label: {
                        HStack {
                            Label("Sync Vault Now", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if store.syncInProgress {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(store.syncInProgress)

                    Button("Lock Vault") {
                        Task {
                            try? await store.lock()
                        }
                    }
                }

                Section("Security") {
                    Toggle("Unlock with Face ID", isOn: $store.isBiometricUnlockEnabled)
                    Toggle("Allow device passcode fallback", isOn: $store.allowDevicePasscodeFallback)
                        .disabled(!store.isBiometricUnlockEnabled)

                    Picker(
                        "Vault lock timeout",
                        selection: Binding(
                            get: { lifecycleCoordinator.lockTimeoutOption },
                            set: { lifecycleCoordinator.setLockTimeout($0) }
                        )
                    ) {
                        ForEach(VaultLockTimeoutOption.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                }

                Section("Clipboard & TOTP") {
                    Picker("Clear clipboard after", selection: $store.clipboardClearTimeoutSeconds) {
                        Text("15 seconds").tag(TimeInterval(15))
                        Text("30 seconds").tag(TimeInterval(30))
                        Text("1 minute").tag(TimeInterval(60))
                        Text("2 minutes").tag(TimeInterval(120))
                        Text("Never").tag(TimeInterval(0))
                    }
                    Toggle("Auto-copy TOTP code", isOn: $store.autoCopyTotp)
                    Button("Clear Clipboard Now") {
                        clipboardBanner.clearClipboardNow(store: store)
                    }
                }

                Section("AutoFill") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Enable Real Coffee in iOS Settings")
                            .font(.subheadline.weight(.medium))
                        Text("Open Settings > General > AutoFill & Passwords and enable Real Coffee under AutoFill Passwords and Passkeys.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)

                    if store.status == .unlocked {
                        Button {
                            Task {
                                await syncAutoFillIdentities()
                            }
                        } label: {
                            HStack {
                                Label("Sync AutoFill Passwords", systemImage: "key.viewfinder")
                                Spacer()
                                if isSyncingAutoFill {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isSyncingAutoFill)
                    }

                    if let autoFillSyncMessage {
                        Text(autoFillSyncMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if store.status != .signedOut {
                    Section {
                        Button("Sign Out", role: .destructive) {
                            isConfirmingSignOut = true
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .confirmationDialog(
                "Sign out of this account?",
                isPresented: $isConfirmingSignOut,
                titleVisibility: .visible
            ) {
                Button("Sign Out", role: .destructive) {
                    Task {
                        try? await store.signOut()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Local encrypted vault data and saved biometric keys on this device will be cleared.")
            }
        }
    }

    private var statusText: String {
        switch store.status {
        case .signedOut: return "Signed Out"
        case .locked: return "Locked"
        case .unlocked: return "Unlocked"
        }
    }

    private func kdfDescription(_ kdf: FfiKdfConfig) -> String {
        switch kdf {
        case .pbkdf2(let iterations):
            return "PBKDF2-SHA256 (\(iterations) iterations)"
        case .argon2id(let iterations, let memoryMb, let parallelism):
            return "Argon2id (\(iterations) iter, \(memoryMb) MB, \(parallelism) threads)"
        }
    }

    private func syncAutoFillIdentities() async {
        isSyncingAutoFill = true
        autoFillSyncMessage = nil
        defer { isSyncingAutoFill = false }

        do {
            try await store.credentialIdentitySyncService.sync(
                items: store.items,
                frecency: store.frecency
            )
            autoFillSyncMessage = "AutoFill credential store synced."
        } catch {
            autoFillSyncMessage = error.localizedDescription
        }
    }
}
