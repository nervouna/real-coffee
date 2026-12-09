import RealCoffeeKit
import SwiftUI

struct SignInView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    @State private var revealPassword = false

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                Text("Real Coffee")
                    .font(.largeTitle.weight(.semibold))
                Text("Sign in to your Vaultwarden or Bitwarden server")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Server URL")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("https://vault.example.com", text: $authViewModel.serverUrl)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.URL)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Email")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("you@example.com", text: $authViewModel.email)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.emailAddress)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Master Password")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if revealPassword {
                            TextField("Master password", text: $authViewModel.masterPassword)
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("Master password", text: $authViewModel.masterPassword)
                                .textFieldStyle(.roundedBorder)
                                .romanOnlyInput()
                        }
                        Button {
                            revealPassword.toggle()
                        } label: {
                            Image(systemName: revealPassword ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(revealPassword ? "Hide password" : "Reveal password")
                    }
                }

                if let errorMessage = authViewModel.errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    Task {
                        await authViewModel.signIn(store: store)
                    }
                } label: {
                    HStack(spacing: 8) {
                        if authViewModel.isLoading {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Sign In")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(authViewModel.isLoading)
                .keyboardShortcut(.defaultAction)
            }
            .frame(width: 360)
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $authViewModel.isTwoFactorSheetPresented) {
            TwoFactorChallengeSheet(store: store, authViewModel: authViewModel)
        }
    }
}

struct TwoFactorChallengeSheet: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel

    private var availableProviders: [FfiTwoFactorProvider] {
        let providers = authViewModel.twoFactorChallenge?.providers ?? []
        return providers.isEmpty ? [.authenticator] : providers
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Two-Factor Verification")
                .font(.title2.weight(.semibold))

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

            TextField("6-digit verification code", text: $authViewModel.twoFactorCode)
                .textFieldStyle(.roundedBorder)
                .font(.system(.title3, design: .monospaced))

            Toggle("Remember this device", isOn: $authViewModel.rememberDevice)

            if let errorMessage = authViewModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel", role: .cancel) {
                    authViewModel.cancelTwoFactor()
                }
                Spacer()
                Button {
                    Task {
                        await authViewModel.submitTwoFactor(store: store)
                    }
                } label: {
                    if authViewModel.isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Verify")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(authViewModel.isLoading)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 380)
    }
}
