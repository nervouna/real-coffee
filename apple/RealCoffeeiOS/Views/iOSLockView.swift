import LocalAuthentication
import RealCoffeeKit
import SwiftUI

struct iOSLockView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    @State private var isConfirmingSignOut = false

    private var biometricButtonTitle: String {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        return context.biometryType == .touchID ? "Unlock with Touch ID" : "Unlock with Face ID"
    }

    private var biometricSystemImage: String {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        return context.biometryType == .touchID ? "touchid" : "faceid"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.tint)
                        Text("Vault Locked")
                            .font(.title.weight(.semibold))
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
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }

                if store.canUnlockWithBiometrics {
                    Section {
                        Button {
                            Task {
                                await authViewModel.unlockWithBiometrics(store: store)
                            }
                        } label: {
                            HStack {
                                Spacer()
                                Label(biometricButtonTitle, systemImage: biometricSystemImage)
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                        .disabled(authViewModel.isLoading)
                    }
                }

                Section("Master Password") {
                    SecureField("Enter master password", text: $authViewModel.unlockPassword)

                    if let errorMessage = authViewModel.errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }

                    Button {
                        Task {
                            await authViewModel.unlockWithPassword(store: store)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            if authViewModel.isLoading {
                                ProgressView()
                            }
                            Text("Unlock")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(authViewModel.isLoading)
                }

                Section {
                    Button("Sign Out", role: .destructive) {
                        isConfirmingSignOut = true
                    }
                }
            }
            .navigationTitle("Locked")
            .navigationBarTitleDisplayMode(.inline)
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
                Text("Local encrypted vault data and saved biometric keys on this device will be cleared.")
            }
        }
    }
}
