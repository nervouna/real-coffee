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
    @ScaledMetric(relativeTo: .title) private var symbolSize = iOSLayout.signInSymbolSize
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

    var twoFactorPresentation: Binding<Bool> {
        Binding(
            get: { authViewModel.isTwoFactorSheetPresented },
            set: { presented in
                if !presented {
                    authViewModel.cancelTwoFactor()
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: iOSLayout.controlGap) {
                        Image(systemName: "cup.and.saucer.fill")
                            .font(.system(size: symbolSize))
                            .foregroundStyle(.tint)
                        Text("Real Coffee")
                            .font(iOSLayout.entryTitle)
                        Text("Sign in to your Vaultwarden or Bitwarden server")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, iOSLayout.controlGap)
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
                        HStack(spacing: iOSLayout.controlGap) {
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
            .sheet(isPresented: twoFactorPresentation) {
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

struct iOSTwoFactorSubmission {
    private let epoch: UInt64
    private let serverUrl: String
    private let email: String
    private let challenge: FfiTwoFactorChallenge
    private let provider: FfiTwoFactorProvider
    private let code: String

    @MainActor
    init?(_ auth: AuthViewModel, store: VaultStore) {
        guard auth.isTwoFactorSheetPresented, !auth.isLoading, let challenge = auth.twoFactorChallenge else {
            return nil
        }
        epoch = store.sessionEpoch
        serverUrl = auth.serverUrl
        email = auth.email
        self.challenge = challenge
        provider = auth.selectedTwoFactorProvider
        code = auth.twoFactorCode
        if iOSTwoFactorChallengeSheet.codeKeyboardType(for: provider) == .numberPad, code.count != 6 {
            return nil
        }
    }

    @MainActor
    @discardableResult
    func perform(store: VaultStore, authViewModel: AuthViewModel, userDefaults: UserDefaults) async -> Bool {
        guard !Task.isCancelled, store.sessionEpoch == epoch,
              let current = Self(authViewModel, store: store) else { return false }
        guard current.challenge == challenge, current.provider == provider, current.code == code else {
            return false
        }
        guard current.serverUrl == serverUrl, current.email == email else {
            authViewModel.twoFactorCode = ""
            return false
        }
        await authViewModel.submitTwoFactor(store: store)
        guard authViewModel.serverUrl == serverUrl, authViewModel.email == email,
              authViewModel.selectedTwoFactorProvider == provider else {
            return false
        }
        if store.status == .unlocked {
            authViewModel.saveRememberedAccount(to: userDefaults)
            return false
        }
        guard authViewModel.isTwoFactorSheetPresented, authViewModel.twoFactorCode == code,
              authViewModel.errorMessage != nil else {
            return false
        }
        authViewModel.twoFactorCode = ""
        return true
    }
}

struct iOSTwoFactorChallengeSheet: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    let userDefaults: UserDefaults
    @State private var submissionQueued = false
    @FocusState private var codeFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func codeKeyboardType(for provider: FfiTwoFactorProvider) -> UIKeyboardType {
        switch provider {
        case .authenticator, .email:
            return .numberPad
        default:
            return .numbersAndPunctuation
        }
    }

    static func filteredCode(_ input: String, for provider: FfiTwoFactorProvider) -> String {
        guard codeKeyboardType(for: provider) == .numberPad else { return input }
        let digits = input.lazy.filter { $0.isASCII && $0.isNumber }
        return String(digits.prefix(6))
    }

    private var availableProviders: [FfiTwoFactorProvider] {
        let providers = authViewModel.twoFactorChallenge?.providers ?? []
        return providers.isEmpty ? [.authenticator] : providers
    }

    private var keyboard: UIKeyboardType {
        Self.codeKeyboardType(for: authViewModel.selectedTwoFactorProvider)
    }

    private var isSubmitting: Bool {
        submissionQueued || authViewModel.isLoading
    }

    private var code: Binding<String> {
        let provider = authViewModel.selectedTwoFactorProvider
        return Binding {
            authViewModel.twoFactorCode
        } set: { input in
            guard authViewModel.isTwoFactorSheetPresented, !isSubmitting,
                  provider == authViewModel.selectedTwoFactorProvider else { return }
            let filtered = Self.filteredCode(input, for: provider)
            guard authViewModel.twoFactorCode != filtered else { return }
            authViewModel.twoFactorCode = filtered
            authViewModel.errorMessage = nil
            if Self.codeKeyboardType(for: provider) == .numberPad, filtered.count == 6 {
                submitTwoFactor()
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: iOSLayout.contentInset) {
                        VStack(spacing: iOSLayout.labelGap) {
                            Text("Verification code")
                                .font(.title2.weight(.semibold))
                            Text(authViewModel.email)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        codeEntry
                        if let errorMessage = authViewModel.errorMessage {
                            Text(errorMessage)
                                .font(.callout)
                                .foregroundStyle(.red)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }

                Section {
                    if availableProviders.count > 1 {
                        Picker("Method", selection: Binding(
                            get: { authViewModel.selectedTwoFactorProvider },
                            set: { selectProvider($0) }
                        )) {
                            ForEach(availableProviders, id: \.self) { provider in
                                Text(AuthViewModel.providerDisplayName(provider)).tag(provider)
                            }
                        }
                    }
                    Toggle("Remember this device", isOn: $authViewModel.rememberDevice)
                }
                .disabled(isSubmitting)
            }
            .navigationTitle("Two-Step")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        authViewModel.cancelTwoFactor()
                    }
                    .disabled(authViewModel.isLoading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: submitTwoFactor) {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Text("Verify")
                        }
                    }
                    .disabled(isSubmitting || iOSTwoFactorSubmission(authViewModel, store: store) == nil)
                }
            }
            .onAppear { codeFocused = true }
            .onChange(of: authViewModel.selectedTwoFactorProvider) { codeFocused = true }
        }
        .interactiveDismissDisabled(isSubmitting)
    }

    @ViewBuilder
    private var codeEntry: some View {
        let field = TextField("", text: code)
            .keyboardType(keyboard)
            .textContentType(.oneTimeCode)
            .accessibilityLabel("Verification Code")
            .focused($codeFocused)
            .submitLabel(.go)
            .onSubmit(submitTwoFactor)

        if keyboard == .numberPad {
            VStack(spacing: iOSLayout.controlGap) {
                if dynamicTypeSize.isAccessibilitySize {
                    digitRow(0..<3)
                    digitRow(3..<6)
                } else {
                    digitRow(0..<6)
                }
            }
            .accessibilityHidden(true)
            .overlay {
                field
                    .font(iOSLayout.digitFont)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .environment(\.layoutDirection, .leftToRight)
        } else {
            field
                .font(.system(.title3, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .disabled(isSubmitting)
        }
    }

    private func digitRow(_ positions: Range<Int>) -> some View {
        let digits = Array(authViewModel.twoFactorCode)
        return HStack(spacing: iOSLayout.controlGap) {
            ForEach(positions, id: \.self) { index in
                let active = codeFocused && index == digits.count
                Text(index < digits.count ? String(digits[index]) : " ")
                    .font(iOSLayout.digitFont.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(maxWidth: iOSLayout.digitWidth, minHeight: iOSLayout.minimumControlHeight)
                    .padding(.vertical, iOSLayout.controlGap)
                    .background(
                        Color(uiColor: .secondarySystemGroupedBackground),
                        in: .rect(cornerRadius: iOSLayout.digitRadius)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: iOSLayout.digitRadius)
                            .strokeBorder(active ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: active ? 2 : 1)
                    }
            }
        }
    }

    func selectProvider(_ provider: FfiTwoFactorProvider) {
        guard !isSubmitting, provider != authViewModel.selectedTwoFactorProvider else { return }
        authViewModel.twoFactorCode = ""
        authViewModel.errorMessage = nil
        authViewModel.selectedTwoFactorProvider = provider
    }

    private func submitTwoFactor() {
        guard !submissionQueued, let attempt = iOSTwoFactorSubmission(authViewModel, store: store) else { return }
        submissionQueued = true
        Task {
            let shouldRefocus = await attempt.perform(
                store: store, authViewModel: authViewModel, userDefaults: userDefaults
            )
            submissionQueued = false
            if shouldRefocus {
                codeFocused = true
            }
        }
    }
}
