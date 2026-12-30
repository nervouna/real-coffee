import RealCoffeeKit
import SwiftUI

struct ItemEditorSheet: View {
    let session: ItemEditorSession
    @Bindable private var viewModel: ItemEditorViewModel

    init(session: ItemEditorSession) {
        self.session = session
        viewModel = session.draft
    }

    static func presentation(_ editor: Binding<ItemEditorSession?>) -> Binding<ItemEditorSession?> {
        let current = editor.wrappedValue
        return Binding(
            get: { editor.wrappedValue },
            set: { next in
                if next == nil, let current, current === editor.wrappedValue {
                    current.requestDismissal()
                }
            }
        )
    }

    private var store: VaultStore { session.store }
    private var draftState: DraftState { session.draftState }

    private var cancelButton: some View {
        Button("Cancel", action: session.cancel)
            .disabled(!session.permits(.cancel))
    }

    private var discardPrompt: Binding<Bool> {
        let request = session.confirmation
        return Binding(
            get: { request != nil && request == session.confirmation && draftState != .expired },
            set: { showing in
                if !showing, let request { session.dismissPrompt(request) }
            }
        )
    }

    private var generator: Binding<ItemEditorSession.GeneratorRequest?> {
        let request = session.generator
        return Binding(
            get: { session.generator },
            set: { next in
                if next == nil, let request { session.closeGenerator(request) }
            }
        )
    }

    var body: some View {
        ZStack {
            if draftState.showsDraft {
                editor
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    if let warning = draftState.warning {
                        Text(warning)
                    }
                    if draftState == .requiresVerification, let gate = session.access?.draftVerification {
                        RepromptForm(store: store, splitViewModel: gate.model)
                            .environment(\.vaultDetailAccess, gate.access)
                            .id(gate.access.target)
                    }
                    cancelButton
                }
                .padding(24)
            }
        }
        .frame(width: 560, height: 600)
        .background {
            VaultWindowMarker(marker: session.marker)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .focusedSceneValue(\.vaultEditor, session)
        .interactiveDismissDisabled()
        .onExitCommand(perform: session.cancel)
        .onChange(of: draftState, initial: true) { session.stateChanged() }
        .alert("Discard Changes?", isPresented: discardPrompt, presenting: session.confirmation) { request in
            Button("Keep Editing", role: .cancel) { session.keepEditing(request) }
                .keyboardShortcut(.defaultAction)
            Button("Discard Changes", role: .destructive) { session.discard(request) }
        } message: { _ in
            Text("Your unsaved edits will be lost.")
        }
        .sheet(item: generator) { request in
            if session.generator == request {
                GeneratorView(
                    store: store,
                    insertTitle: viewModel.isApiCredential ? "Use Credential" : "Use Password",
                    canUseValue: { session.canUse(request) }
                ) { generated in
                    session.insert(generated, from: request)
                }
                .background {
                    VaultWindowMarker(marker: session.generatorMarker)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .onDisappear { session.closeGenerator(request) }
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if viewModel.isDuplicate {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Duplicate Item")
                            .font(.title2.weight(.semibold))
                        Text("Save creates a new item and leaves the original unchanged.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(viewModel.isEditing ? "Edit Item" : "New Item")
                        .font(.title2.weight(.semibold))
                }
                Spacer()
            }
            .padding(20)

            Divider()

            if let warning = draftState.warning {
                Text(warning)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
            }

            Form {
                Section("General") {
                    if !viewModel.isEditing && !viewModel.isDuplicate && !viewModel.isApiCredential {
                        Picker("Type", selection: $viewModel.cipherType) {
                            Text("Login").tag(FfiCipherType.login)
                            Text("Card").tag(FfiCipherType.card)
                            Text("Identity").tag(FfiCipherType.identity)
                            Text("Secure Note").tag(FfiCipherType.secureNote)
                            Text("SSH Key").tag(FfiCipherType.sshKey)
                        }
                    }
                    TextField("Name", text: $viewModel.name)
                    Picker("Folder", selection: $viewModel.folderId) {
                        Text("No Folder").tag(String?.none)
                        if let id = viewModel.folderId, store.folderChoice(id: id) == nil {
                            Text("Folder unavailable").tag(String?.some(id)).disabled(true)
                        }
                        ForEach(store.folderChoices) { folder in
                            Text(folder.title).tag(String?.some(folder.id))
                        }
                    }
                    Toggle("Favorite", isOn: $viewModel.favorite)
                    Toggle("Master password reprompt", isOn: $viewModel.reprompt)
                        .disabled(viewModel.requiresDuplicateReprompt)
                }

                switch viewModel.cipherType {
                case .login where viewModel.isApiCredential:
                    apiCredentialSection
                case .login:
                    loginSection
                case .card:
                    cardSection
                case .identity:
                    identitySection
                case .sshKey:
                    if !viewModel.isEditing {
                        sshKeySection
                    }
                case .secureNote, .other:
                    EmptyView()
                }

                customFieldsSection

                Section("Notes") {
                    if viewModel.cipherType == .secureNote {
                        EnvironmentSourceEditor(session: session)
                            .id(ObjectIdentifier(session))
                            .frame(height: 168)
                    } else {
                        TextEditor(text: $viewModel.notes)
                            .frame(minHeight: 80)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(session.submitting || viewModel.isSaving)

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            Divider()

            HStack {
                cancelButton
                Spacer()
                Button("Save") {
                    session.save()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!session.permits(.save))
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private var loginSection: some View {
        Section("Login Credentials") {
            TextField("Username", text: $viewModel.loginUsername)
            HStack {
                SecureField("Password", text: $viewModel.loginPassword)
                    .romanOnlyInput()
                Button {
                    session.openGenerator()
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .help("Generate Password")
                .disabled(!session.permits(.generator))
            }
            TextField(text: $viewModel.loginTotp) {
                Text(verbatim: "TOTP Secret or otpauth:// URI")
            }
        }

        Section("Websites") {
            ForEach($viewModel.loginUris) { $entry in
                HStack {
                    TextField(text: $entry.uri, prompt: Text(verbatim: "https://example.com")) {
                        Text("Website")
                    }
                    .labelsHidden()
                    .accessibilityLabel("Website")
                    Button(role: .destructive) {
                        viewModel.removeLoginUri(id: entry.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button("Add Website") {
                session.addWebsite()
            }
            .disabled(!session.permits(.addWebsite))
        }
    }

    @ViewBuilder
    private var apiCredentialSection: some View {
        Section("API Credential") {
            HStack {
                SecureField("Credential", text: $viewModel.loginPassword)
                    .romanOnlyInput()
                Button {
                    session.openGenerator()
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .help("Generate Credential")
                .disabled(!session.permits(.generator))
            }
            TextField("Key ID", text: $viewModel.loginUsername)
            ForEach($viewModel.loginUris) { $entry in
                HStack {
                    TextField(text: $entry.uri, prompt: Text(verbatim: "https://api.example.com")) {
                        Text("Endpoint")
                    }
                    Button(role: .destructive) {
                        viewModel.removeLoginUri(id: entry.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button("Add Endpoint") {
                session.addWebsite()
            }
            .disabled(!session.permits(.addWebsite))
            Toggle("Expires", isOn: expiryEnabled)
            if viewModel.expiry != nil {
                DatePicker("Expiry Date", selection: expiryDate, displayedComponents: .date)
            }
        }
    }

    private var expiryEnabled: Binding<Bool> {
        Binding(
            get: { viewModel.expiry != nil },
            set: { enabled in
                viewModel.expiry = enabled ? ItemEditorViewModel.expiryString(from: .now) : nil
            }
        )
    }

    private var expiryDate: Binding<Date> {
        Binding(
            get: { viewModel.expiry.flatMap(ItemEditorViewModel.expiryDate(from:)) ?? .now },
            set: { viewModel.expiry = ItemEditorViewModel.expiryString(from: $0) }
        )
    }

    private var sshKeySection: some View {
        Section("SSH Key") {
            HStack {
                if viewModel.sshPrivateKey.isEmpty {
                    SecureField(
                        "Private Key",
                        text: Binding(
                            get: { viewModel.sshPrivateKey },
                            set: { viewModel.setSshPrivateKey($0) }
                        )
                    )
                    .romanOnlyInput()
                } else {
                    LabeledContent("Private Key") {
                        Text(String(repeating: "\u{2022}", count: 12))
                            .lineLimit(1)
                    }
                    Button("Clear") {
                        viewModel.setSshPrivateKey("")
                    }
                }
                Button("Generate") {
                    viewModel.generateSshKey()
                }
            }
            if let error = viewModel.sshKeyError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if let publicKey = viewModel.sshPublicKey {
                LabeledContent("Public Key") {
                    Text(publicKey)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if let fingerprint = viewModel.sshFingerprint {
                LabeledContent("Fingerprint") {
                    Text(fingerprint)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var cardSection: some View {
        Section("Card Details") {
            TextField("Cardholder Name", text: $viewModel.cardholderName)
            HStack {
                SecureField("Card Number", text: $viewModel.cardNumber)
                    .romanOnlyInput()
                if let brand = viewModel.detectedCardBrand {
                    Text(brand)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }
            TextField("Expiration Month (MM)", text: $viewModel.cardExpMonth)
            TextField("Expiration Year (YYYY)", text: $viewModel.cardExpYear)
            SecureField("Security Code", text: $viewModel.cardCode)
                .romanOnlyInput()
        }
    }

    private var identitySection: some View {
        Group {
            Section("Personal") {
                TextField("Title", text: $viewModel.identityTitle)
                TextField("First Name", text: $viewModel.identityFirstName)
                TextField("Middle Name", text: $viewModel.identityMiddleName)
                TextField("Last Name", text: $viewModel.identityLastName)
                TextField("Username", text: $viewModel.identityUsername)
                TextField("Company", text: $viewModel.identityCompany)
            }
            Section("Contact & Address") {
                TextField("Email", text: $viewModel.identityEmail)
                TextField("Phone", text: $viewModel.identityPhone)
                TextField("Address 1", text: $viewModel.identityAddress1)
                TextField("Address 2", text: $viewModel.identityAddress2)
                TextField("Address 3", text: $viewModel.identityAddress3)
                TextField("City", text: $viewModel.identityCity)
                TextField("State", text: $viewModel.identityState)
                TextField("Postal Code", text: $viewModel.identityPostalCode)
                TextField("Country", text: $viewModel.identityCountry)
            }
            Section("Identification") {
                SecureField("SSN", text: $viewModel.identitySsn)
                    .romanOnlyInput()
                SecureField("Passport Number", text: $viewModel.identityPassportNumber)
                    .romanOnlyInput()
                SecureField("License Number", text: $viewModel.identityLicenseNumber)
                    .romanOnlyInput()
            }
        }
    }

    private var customFieldsSection: some View {
        Section("Custom Fields") {
            ForEach($viewModel.customFields) { $field in
                HStack(spacing: 8) {
                    TextField("Field name", text: $field.name)
                    if field.fieldType == .hidden {
                        SecureField("Value", text: $field.value)
                            .romanOnlyInput()
                    } else {
                        TextField("Value", text: $field.value)
                    }
                    if field.fieldType == .text || field.fieldType == .hidden || field.fieldType == .boolean {
                        Picker("Type", selection: $field.fieldType) {
                            Text("Text").tag(FfiFieldType.text)
                            Text("Hidden").tag(FfiFieldType.hidden)
                            Text("Boolean").tag(FfiFieldType.boolean)
                        }
                        .labelsHidden()
                        .frame(width: 90)
                    } else {
                        Text("Preserved")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 90)
                    }
                    Button(role: .destructive) {
                        viewModel.removeCustomField(id: field.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            HStack {
                Button("Add Text Field") {
                    session.addField(secret: false)
                }
                Button("Add Hidden Field") {
                    session.addField(secret: true)
                }
            }
            .disabled(!session.permits(.addField))
        }
    }
}
