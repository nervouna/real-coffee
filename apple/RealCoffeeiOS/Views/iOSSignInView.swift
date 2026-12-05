import RealCoffeeKit
import SwiftUI

struct iOSSignInView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    let userDefaults: UserDefaults
    @State private var revealPassword = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "cup.and.saucer.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.tint)
                        Text("Real Coffee")
                            .font(.title.weight(.semibold))
                        Text("Sign in to your Vaultwarden or Bitwarden server")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }

                Section("Server & Account") {
                    TextField("Server URL", text: $authViewModel.serverUrl)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Email", text: $authViewModel.email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack {
                        if revealPassword {
                            TextField("Master Password", text: $authViewModel.masterPassword)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("Master Password", text: $authViewModel.masterPassword)
                        }

                        Button {
                            revealPassword.toggle()
                        } label: {
                            Image(systemName: revealPassword ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(revealPassword ? "Hide password" : "Reveal password")
                    }
                }

                if let errorMessage = authViewModel.errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task {
                            await authViewModel.signIn(store: store)
                            if store.status == .unlocked {
                                authViewModel.saveRememberedAccount(to: userDefaults)
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            if authViewModel.isLoading {
                                ProgressView()
                            }
                            Text("Sign In")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(authViewModel.isLoading)
                }
            }
            .navigationTitle("Sign In")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $authViewModel.isTwoFactorSheetPresented) {
                iOSTwoFactorChallengeSheet(
                    store: store,
                    authViewModel: authViewModel,
                    userDefaults: userDefaults
                )
            }
        }
    }
}

struct iOSTwoFactorChallengeSheet: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    let userDefaults: UserDefaults

    private var availableProviders: [FfiTwoFactorProvider] {
        let providers = authViewModel.twoFactorChallenge?.providers ?? []
        return providers.isEmpty ? [.authenticator] : providers
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Enter the verification code for \(authViewModel.email).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if availableProviders.count > 1 {
                        Picker("Method", selection: $authViewModel.selectedTwoFactorProvider) {
                            ForEach(availableProviders, id: \.self) { provider in
                                Text(AuthViewModel.providerDisplayName(provider)).tag(provider)
                            }
                        }
                    }

                    TextField("Verification Code", text: $authViewModel.twoFactorCode)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .font(.system(.title3, design: .monospaced))

                    Toggle("Remember this device", isOn: $authViewModel.rememberDevice)
                }

                if let errorMessage = authViewModel.errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Two-Factor Verification")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        authViewModel.cancelTwoFactor()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            await authViewModel.submitTwoFactor(store: store)
                            if store.status == .unlocked {
                                authViewModel.saveRememberedAccount(to: userDefaults)
                            }
                        }
                    } label: {
                        if authViewModel.isLoading {
                            ProgressView()
                        } else {
                            Text("Verify")
                        }
                    }
                    .disabled(authViewModel.isLoading)
                }
            }
        }
    }
}
