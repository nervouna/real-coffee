import RealCoffeeKit
import SwiftUI

struct iOSSettingsView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @Bindable var clipboardBanner: ClipboardBannerController
    @State private var autoFillHelper: AutoFillSettingsHelper
    @State private var isConfirmingSignOut = false
    @State private var isSyncingAutoFill = false
    @State private var autoFillSyncMessage: String?

    init(
        store: VaultStore,
        splitViewModel: VaultSplitViewModel,
        lifecycleCoordinator: iOSAppLifecycleCoordinator,
        clipboardBanner: ClipboardBannerController,
        autoFillHelper: AutoFillSettingsHelper? = nil
    ) {
        self.store = store
        self.splitViewModel = splitViewModel
        self.lifecycleCoordinator = lifecycleCoordinator
        self.clipboardBanner = clipboardBanner
        let syncService = store.credentialIdentitySyncService
        let resolvedHelper = autoFillHelper ?? AutoFillSettingsHelper(
            fetchIsEnabled: {
                await syncService.isEnabled()
            }
        )
        self._autoFillHelper = State(initialValue: resolvedHelper)
    }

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

                Section("Vault List") {
                    Toggle("Hide empty categories", isOn: $splitViewModel.hidesEmptyCategories)
                    Toggle("Show website icons", isOn: $store.showWebsiteIcons)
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
                    LabeledContent("Status") {
                        if autoFillHelper.isRefreshing && !autoFillHelper.hasCheckedStatus {
                            ProgressView()
                        } else {
                            HStack {
                                Image(systemName: autoFillHelper.isEnabled ? "checkmark.circle.fill" : "exclamationmark.circle")
                                    .accessibilityHidden(true)
                                Text(autoFillHelper.isEnabled ? "Enabled" : "Not Enabled")
                            }
                            .font(iOSLayout.statusFont)
                            .foregroundStyle(autoFillHelper.isEnabled ? .green : .orange)
                        }
                    }

                    if autoFillHelper.canRequestTurnOn {
                        Button {
                            Task {
                                await autoFillHelper.requestEnableAutoFill()
                            }
                        } label: {
                            HStack {
                                Label("Enable AutoFill", systemImage: "checkmark.shield")
                                Spacer()
                                if autoFillHelper.isRequestingTurnOn {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(autoFillHelper.isRequestingTurnOn)
                    }

                    Button {
                        Task {
                            await autoFillHelper.openAutoFillSettings { url in
                                openURL(url)
                            }
                        }
                    } label: {
                        HStack {
                            Label("Open AutoFill Settings", systemImage: "gear")
                            Spacer()
                            if autoFillHelper.isOpeningSettings {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(autoFillHelper.isOpeningSettings)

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

                    if let autoFillErrorMessage = autoFillHelper.lastErrorMessage {
                        Text(autoFillErrorMessage)
                            .font(iOSLayout.statusCaption)
                            .foregroundStyle(.red)
                    }

                    if let autoFillSyncMessage {
                        Text(autoFillSyncMessage)
                            .font(iOSLayout.statusCaption)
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
            .task {
                await autoFillHelper.refreshStatus()
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active else {
                    return
                }
                Task {
                    await autoFillHelper.refreshStatus()
                }
            }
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
                items: store.withoutQuarantinedPasskeys(store.items),
                frecency: store.frecency
            )
            autoFillSyncMessage = "AutoFill credential store synced."
        } catch {
            autoFillSyncMessage = error.localizedDescription
        }
    }
}
