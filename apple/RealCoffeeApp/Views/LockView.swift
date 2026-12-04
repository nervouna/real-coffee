import RealCoffeeKit
import SwiftUI

struct LockView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    @State private var isConfirmingSignOut = false

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                Text("Vault Locked")
                    .font(.largeTitle.weight(.semibold))
                if let email = store.email {
                    Text(email)
                        .font(.subheadline.weight(.medium))
                }
                if let baseUrl = store.baseUrl {
                    Text(baseUrl)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                if store.canUnlockWithBiometrics {
                    Button {
                        Task {
                            await authViewModel.unlockWithBiometrics(store: store)
                        }
                    } label: {
                        Label("Unlock with Touch ID", systemImage: "touchid")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(authViewModel.isLoading)

                    Divider()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Master Password")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    SecureField("Enter master password", text: $authViewModel.unlockPassword)
                        .textFieldStyle(.roundedBorder)
                }

                if let errorMessage = authViewModel.errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button("Sign Out", role: .destructive) {
                        isConfirmingSignOut = true
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    Button {
                        Task {
                            await authViewModel.unlockWithPassword(store: store)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if authViewModel.isLoading {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text("Unlock")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(authViewModel.isLoading)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .frame(width: 340)
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: store.status) {
            guard store.status == .locked else {
                return
            }
            await authViewModel.triggerAutoBiometricUnlockIfNeeded(store: store)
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
}
