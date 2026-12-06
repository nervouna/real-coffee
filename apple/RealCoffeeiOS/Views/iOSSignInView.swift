import RealCoffeeKit
import SwiftUI

enum SignInFocusField: Hashable {
    case serverUrl
    case email
    case masterPassword
}

enum SignInSubmitOutcome: Equatable {
    case focus(SignInFocusField)
    case submit
    case ignore
}

struct iOSSignInView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    let userDefaults: UserDefaults
    @State private var revealPassword = false
    @FocusState private var focusedField: SignInFocusField?

    static func nextFocusField(after field: SignInFocusField) -> SignInFocusField? {
        switch field {
        case .serverUrl:
            return .email
        case .email:
            return .masterPassword
        case .masterPassword:
            return nil
        }
    }

    static func submitOutcome(after field: SignInFocusField, isLoading: Bool) -> SignInSubmitOutcome {
        if let nextField = nextFocusField(after: field) {
            return .focus(nextField)
        }
        return isLoading ? .ignore : .submit
    }

    static func shouldPreserveMasterPasswordFocusOnRevealToggle(currentFocus: SignInFocusField?) -> Bool {
        currentFocus == .masterPassword
    }

    @MainActor
    static func performSignIn(
        store: VaultStore,
        authViewModel: AuthViewModel,
        userDefaults: UserDefaults
    ) async {
        guard !authViewModel.isLoading else {
            return
        }
        await authViewModel.signIn(store: store)
        if store.status == .unlocked {
            authViewModel.saveRememberedAccount(to: userDefaults)
        }
    }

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
                        .focused($focusedField, equals: .serverUrl)
                        .submitLabel(.next)
                        .onSubmit {
                            handleSubmit(from: .serverUrl)
                        }

                    TextField("Email", text: $authViewModel.email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .email)
                        .submitLabel(.next)
                        .onSubmit {
                            handleSubmit(from: .email)
                        }

                    HStack {
                        if revealPassword {
                            TextField("Master Password", text: $authViewModel.masterPassword)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($focusedField, equals: .masterPassword)
                                .submitLabel(.go)
                                .onSubmit {
                                    handleSubmit(from: .masterPassword)
                                }
                        } else {
                            SecureField("Master Password", text: $authViewModel.masterPassword)
                                .focused($focusedField, equals: .masterPassword)
                                .submitLabel(.go)
                                .onSubmit {
                                    handleSubmit(from: .masterPassword)
                                }
                        }

                        Button {
                            toggleRevealPassword()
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
                        submitSignIn()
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

    private func handleSubmit(from field: SignInFocusField) {
        switch Self.submitOutcome(after: field, isLoading: authViewModel.isLoading) {
        case .focus(let nextField):
            focusedField = nextField
        case .submit:
            submitSignIn()
        case .ignore:
            break
        }
    }

    private func submitSignIn() {
        guard !authViewModel.isLoading else {
            return
        }
        focusedField = nil
        Task {
            await Self.performSignIn(
                store: store,
                authViewModel: authViewModel,
                userDefaults: userDefaults
            )
        }
    }

    private func toggleRevealPassword() {
        let shouldPreserveFocus = Self.shouldPreserveMasterPasswordFocusOnRevealToggle(
            currentFocus: focusedField
        )
        revealPassword.toggle()
        guard shouldPreserveFocus else {
            return
        }
        focusedField = .masterPassword
        Task { @MainActor in
            await Task.yield()
            if focusedField == nil {
                focusedField = .masterPassword
            }
            try? await Task.sleep(for: .milliseconds(50))
            if focusedField == nil {
                focusedField = .masterPassword
            }
        }
    }
}

struct iOSTwoFactorChallengeSheet: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    let userDefaults: UserDefaults

    static let codeKeyboardType: UIKeyboardType = .numbersAndPunctuation

    static func shouldSubmitTwoFactorOnSubmit(isLoading: Bool) -> Bool {
        !isLoading
    }

    @MainActor
    static func performTwoFactorSubmit(
        store: VaultStore,
        authViewModel: AuthViewModel,
        userDefaults: UserDefaults
    ) async {
        guard shouldSubmitTwoFactorOnSubmit(isLoading: authViewModel.isLoading) else {
            return
        }
        await authViewModel.submitTwoFactor(store: store)
        if store.status == .unlocked {
            authViewModel.saveRememberedAccount(to: userDefaults)
        }
    }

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
                        .keyboardType(Self.codeKeyboardType)
                        .textContentType(.oneTimeCode)
                        .font(.system(.title3, design: .monospaced))
                        .submitLabel(.go)
                        .onSubmit {
                            submitTwoFactor()
                        }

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
                        submitTwoFactor()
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

    private func submitTwoFactor() {
        guard Self.shouldSubmitTwoFactorOnSubmit(isLoading: authViewModel.isLoading) else {
            return
        }
        Task {
            await Self.performTwoFactorSubmit(
                store: store,
                authViewModel: authViewModel,
                userDefaults: userDefaults
            )
        }
    }
}
