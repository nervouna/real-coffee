import RealCoffeeKit
import SwiftUI

struct SettingsView: View {
    @Bindable var store: VaultStore
    @State private var isConfirmingSignOut = false

    var body: some View {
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
                if store.status != .signedOut {
                    Button("Sign Out", role: .destructive) {
                        isConfirmingSignOut = true
                    }
                }
            }

            Section("Security") {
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

            Section("Clipboard & TOTP") {
                Picker("Clear concealed clipboard after", selection: $store.clipboardClearTimeoutSeconds) {
                    Text("15 seconds").tag(TimeInterval(15))
                    Text("30 seconds").tag(TimeInterval(30))
                    Text("1 minute").tag(TimeInterval(60))
                    Text("2 minutes").tag(TimeInterval(120))
                    Text("Never").tag(TimeInterval(0))
                }
                Toggle("Auto-copy TOTP code on fill", isOn: $store.autoCopyTotp)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 420)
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
