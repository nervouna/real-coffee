import LocalAuthentication
import RealCoffeeKit
import SwiftUI

struct iOSLockView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    let lifecycleCoordinator: iOSAppLifecycleCoordinator
    @ScaledMetric(relativeTo: .title) private var symbolSize = iOSLayout.lockSymbolSize
    @State private var isConfirmingSignOut = false
    @State private var isSubmittingPassword = false

    private var canSubmitPassword: Bool {
        !authViewModel.isLoading && !authViewModel.unlockPassword.isEmpty
    }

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
                    VStack(spacing: iOSLayout.controlGap) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: symbolSize))
                            .foregroundStyle(.tint)
                        Text("Vault Locked")
                            .font(iOSLayout.entryTitle)
                        if let email = store.email {
                            Text(email)
                                .font(iOSLayout.statusFont)
                        }
                        if let baseUrl = store.baseUrl {
                            Text(baseUrl)
                                .font(iOSLayout.statusCaption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, iOSLayout.controlGap)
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
                        .submitLabel(.go)
                        .onSubmit(submitPassword)

                    if let errorMessage = authViewModel.errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }

                    Button(action: submitPassword) {
                        HStack(spacing: iOSLayout.controlGap) {
                            Spacer()
                            if authViewModel.isLoading {
                                ProgressView()
                            }
                            Text("Unlock")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(isSubmittingPassword || !canSubmitPassword)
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
                await lifecycleCoordinator.triggerAutoBiometricUnlockIfActive(authViewModel: authViewModel)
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

    private func submitPassword() {
        guard !isSubmittingPassword, canSubmitPassword else {
            return
        }
        isSubmittingPassword = true
        Task {
            defer { isSubmittingPassword = false }
            await performPasswordUnlock()
        }
    }

    func performPasswordUnlock() async {
        guard canSubmitPassword else {
            return
        }
        await authViewModel.unlockWithPassword(store: store)
    }
}
