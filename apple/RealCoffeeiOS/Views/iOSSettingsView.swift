import RealCoffeeKit
import SwiftUI

struct iOSSettingsView: View {
    enum Page: String, CaseIterable {
        case account = "Account"
        case security = "Security"
        case vault = "Vault"
        case clipboard = "Clipboard & TOTP"
        case autoFill = "AutoFill"

        var symbol: String {
            switch self {
            case .account: "person.circle"
            case .security: "lock.shield"
            case .vault: "lock.rectangle.stack"
            case .clipboard: "clipboard"
            case .autoFill: "key.viewfinder"
            }
        }
    }

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @Bindable var clipboardBanner: ClipboardBannerController
    @State private var autoFillHelper: AutoFillSettingsHelper
    @State private var isConfirmingSignOut = false
    @State private var sync = iOSSettingsSync()
    @State private var path: [Page]

    init(
        store: VaultStore,
        splitViewModel: VaultSplitViewModel,
        lifecycleCoordinator: iOSAppLifecycleCoordinator,
        clipboardBanner: ClipboardBannerController,
        autoFillHelper: AutoFillSettingsHelper? = nil,
        initialPage: Page? = nil
    ) {
        self.store = store
        self.splitViewModel = splitViewModel
        self.lifecycleCoordinator = lifecycleCoordinator
        self.clipboardBanner = clipboardBanner
        _path = State(initialValue: initialPage.map { [$0] } ?? [])
        _autoFillHelper = State(initialValue: autoFillHelper ?? Self.makeHelper(store))
    }

    private static func makeHelper(_ store: VaultStore) -> AutoFillSettingsHelper {
        #if DEBUG
        if iOSUITestFixture.isActive {
            return iOSUITestFixture.settingsHelper()
        }
        #endif
        let service = store.credentialIdentitySyncService
        return AutoFillSettingsHelper(fetchIsEnabled: { await service.isEnabled() })
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    ForEach(Page.allCases, id: \.self) { page in
                        NavigationLink(value: page) {
                            if page == .autoFill {
                                autoFillSummary
                            } else {
                                Label(page.rawValue, systemImage: page.symbol)
                            }
                        }
                        .accessibilityLabel(page.rawValue)
                        .accessibilityValue(page == .autoFill ? autoFillStatus : "")
                        .accessibilityIdentifier("settings." + page.rawValue)
                    }
                }

                Section {
                    Button("Lock Vault") {
                        Task { try? await store.lock() }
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
            .navigationDestination(for: Page.self) { page in
                Form {
                    switch page {
                    case .account: account
                    case .security: security
                    case .vault: vault
                    case .clipboard: clipboard
                    case .autoFill: autoFill
                    }
                }
                .navigationTitle(page.rawValue)
                .navigationBarTitleDisplayMode(.inline)
            }
            .confirmationDialog(
                "Sign out of this account?",
                isPresented: $isConfirmingSignOut,
                titleVisibility: .visible
            ) {
                Button("Sign Out", role: .destructive) {
                    Task { try? await store.signOut() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Local encrypted vault data and saved biometric keys on this device will be cleared.")
            }
        }
        .task { await autoFillHelper.refreshStatus() }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task { await autoFillHelper.refreshStatus() }
            }
        }
        .onChange(of: autoFillHelper.isEnabled) { _, enabled in
            if !enabled { sync.clearDisabledFeedback() }
        }
    }

    private var autoFillSummary: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: iOSLayout.labelGap))
            : AnyLayout(HStackLayout(spacing: iOSLayout.controlGap))
        return layout {
            Label(Page.autoFill.rawValue, systemImage: Page.autoFill.symbol)
            if !stacked { Spacer(minLength: .zero) }
            Text(autoFillStatus)
                .font(iOSLayout.statusFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var autoFillStatus: String {
        guard autoFillHelper.hasCheckedStatus else { return "Checking…" }
        return autoFillHelper.isEnabled ? "Enabled" : "Not Enabled"
    }

    @ViewBuilder
    private var account: some View {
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
        let busy = store.syncInProgress || sync.vault == .syncing
        action("Sync Vault Now", symbol: "arrow.triangle.2.circlepath", busy: busy) {
            await sync.syncVault(store: store)
        }
        .disabled(!sync.canSyncVault(store: store))
        if !busy { feedback(sync.vault, success: "Vault synced.") }
    }

    @ViewBuilder
    private var security: some View {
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

    @ViewBuilder
    private var vault: some View {
        Toggle("Hide empty categories", isOn: $splitViewModel.hidesEmptyCategories)
        Toggle("Show website icons", isOn: $store.showWebsiteIcons)
    }

    @ViewBuilder
    private var clipboard: some View {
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

    @ViewBuilder
    private var autoFill: some View {
        LabeledContent("Status") {
            if autoFillHelper.isRefreshing && !autoFillHelper.hasCheckedStatus {
                ProgressView()
            } else {
                HStack {
                    Image(systemName: autoFillHelper.isEnabled ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .accessibilityHidden(true)
                    Text(autoFillStatus)
                }
                .font(iOSLayout.statusFont)
                .foregroundStyle(autoFillHelper.isEnabled ? .green : .orange)
            }
        }
        if autoFillHelper.canRequestTurnOn {
            action("Enable AutoFill", symbol: "checkmark.shield", busy: autoFillHelper.isRequestingTurnOn) {
                _ = await autoFillHelper.requestEnableAutoFill()
            }
            .disabled(autoFillHelper.isRefreshing || autoFillHelper.isOpeningSettings)
        }
        action("Open AutoFill Settings", symbol: "gear", busy: autoFillHelper.isOpeningSettings) {
            await autoFillHelper.openAutoFillSettings { url in openURL(url) }
        }
        .disabled(autoFillHelper.isRequestingTurnOn)
        if let message = autoFillHelper.lastErrorMessage {
            Text(message)
                .font(iOSLayout.statusCaption)
                .foregroundStyle(.red)
        }
        if store.status == .unlocked {
            action("Sync AutoFill Passwords", symbol: "key.viewfinder", busy: sync.autoFill == .syncing) {
                await sync.syncAutoFill(store: store, helper: autoFillHelper)
            }
            .disabled(!sync.canSyncAutoFill(store: store, helper: autoFillHelper))
            feedback(sync.autoFill, success: "AutoFill credential store synced.")
        }
    }

    private func action(
        _ title: String, symbol: String, busy: Bool, perform: @escaping @MainActor () async -> Void
    ) -> some View {
        Button {
            Task { await perform() }
        } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                if busy { ProgressView() }
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(busy ? "In progress" : "")
        .disabled(busy)
    }

    @ViewBuilder
    private func feedback(_ status: iOSSettingsSync.Status, success: String) -> some View {
        switch status {
        case .idle, .syncing:
            EmptyView()
        case .complete:
            Text(success)
                .font(iOSLayout.statusCaption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(iOSLayout.statusCaption)
                .foregroundStyle(.red)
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
}
