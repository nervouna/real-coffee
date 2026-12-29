import AppKit
import Carbon
import RealCoffeeKit
import SwiftUI

struct SettingsView: View {
    @Bindable var store: VaultStore
    @Bindable var hotkeyManager: GlobalHotkeyManager
    @Bindable var splitViewModel: VaultSplitViewModel
    @State private var isConfirmingSignOut = false
    @State private var bridgeViewModel: BrowserBridgeViewModel
    @State private var selectedTab: SettingsTab
    private let userDefaults: UserDefaults

    init(
        store: VaultStore,
        hotkeyManager: GlobalHotkeyManager,
        splitViewModel: VaultSplitViewModel,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        self._selectedTab = State(initialValue: SettingsTab.selected(in: userDefaults))
        self.store = store
        self.hotkeyManager = hotkeyManager
        self.splitViewModel = splitViewModel
        self._bridgeViewModel = State(
            initialValue: BrowserBridgeViewModel()
        )
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            ForEach(SettingsTab.allCases) { tab in
                content(for: tab)
                    .tabItem { Label(tab.title, systemImage: tab.symbolName) }
                    .tag(tab)
            }
        }
        .onChange(of: selectedTab) { _, tab in
            SettingsTab.select(tab, in: userDefaults)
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
            Text("Local encrypted vault data and saved biometric keys on this Mac will be cleared.")
        }
    }

    @ViewBuilder
    private func content(for tab: SettingsTab) -> some View {
        switch tab {
        case .general: generalTab
        case .security: securityTab
        case .quickAccess: quickAccessTab
        case .browserBridge: browserBridgeTab
        case .account: accountTab
        }
    }

    private var generalTab: some View {
        Form {
            Toggle("Hide empty categories", isOn: $splitViewModel.hidesEmptyCategories)
            Toggle("Show website icons", isOn: $store.showWebsiteIcons)
            Picker("Clear concealed clipboard after", selection: $store.clipboardClearTimeoutSeconds) {
                Text("15 seconds").tag(TimeInterval(15))
                Text("30 seconds").tag(TimeInterval(30))
                Text("1 minute").tag(TimeInterval(60))
                Text("2 minutes").tag(TimeInterval(120))
                Text("Never").tag(TimeInterval(0))
            }
            Toggle("Auto-copy TOTP code on fill", isOn: $store.autoCopyTotp)
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var securityTab: some View {
        Form {
            Toggle("Unlock with Touch ID", isOn: $store.isBiometricUnlockEnabled)
            Toggle("Allow macOS password fallback", isOn: $store.allowDevicePasscodeFallback)
                .disabled(!store.isBiometricUnlockEnabled)

            Picker("Auto-lock timeout", selection: $store.idleAutoLockTimeoutSeconds) {
                Text("1 minute").tag(TimeInterval(60))
                Text("5 minutes").tag(TimeInterval(300))
                Text("15 minutes").tag(TimeInterval(900))
                Text("30 minutes").tag(TimeInterval(1800))
                Text("1 hour").tag(TimeInterval(3600))
                Text("Never").tag(TimeInterval(0))
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var quickAccessTab: some View {
        Form {
            HotkeyRecorderRow(hotkeyManager: hotkeyManager)
            if let errorMessage = hotkeyManager.registrationError {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text("Press the global shortcut from any app to toggle Quick Access without Accessibility permissions.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Use ⌘C, ⇧⌘C or ⌥⌘C for the fields shown under the results. For a login these copy the password, username and verification code. Select text in the search field to copy it instead.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var browserBridgeTab: some View {
        Form {
            LabeledContent("Chrome Extension ID") {
                Text(bridgeViewModel.extensionId)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }

            LabeledContent("Extension folder") {
                HStack {
                    Text(bridgeViewModel.extensionFolderPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                    Button("Reveal in Finder") {
                        bridgeViewModel.revealExtensionFolder()
                    }
                    .disabled(!bridgeViewModel.extensionFolderExists)
                }
            }

            LabeledContent("Host binary") {
                Text(bridgeViewModel.hostBinaryPath ?? "Not bundled")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }

            LabeledContent("Supported browser") {
                Text(bridgeViewModel.supportedBrowserNames)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            LabeledContent("Installed browsers") {
                Text(
                    bridgeViewModel.installedBrowsers.isEmpty
                        ? "None"
                        : bridgeViewModel.installedBrowsers.map(\.displayName).joined(separator: ", ")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
            }

            HStack {
                Button("Install Host Manifest") {
                    bridgeViewModel.installManifest()
                }
                Button("Remove Host Manifest", role: .destructive) {
                    bridgeViewModel.removeManifest()
                }
            }

            if let statusMessage = bridgeViewModel.statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage = bridgeViewModel.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var accountTab: some View {
        Form {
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
            if store.status != .signedOut {
                Button("Sign Out", role: .destructive) {
                    isConfirmingSignOut = true
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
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

private struct HotkeyRecorderRow: View {
    @Bindable var hotkeyManager: GlobalHotkeyManager
    @State private var isRecording = false
    @State private var keyMonitor: Any?

    var body: some View {
        LabeledContent("Global shortcut") {
            HStack(spacing: 8) {
                Button {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                } label: {
                    Text(isRecording ? "Type shortcut..." : hotkeyManager.configuration.displayString)
                        .font(.system(.body, design: .monospaced).weight(.medium))
                        .frame(minWidth: 110)
                }
                .buttonStyle(.bordered)

                if hotkeyManager.configuration != .default {
                    Button("Reset") {
                        stopRecording()
                        hotkeyManager.resetToDefault()
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) {
                stopRecording()
                return nil
            }
            guard let config = GlobalHotkeyConfiguration(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags
            ) else {
                NSSound.beep()
                return nil
            }
            hotkeyManager.updateConfiguration(config)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        isRecording = false
    }
}
