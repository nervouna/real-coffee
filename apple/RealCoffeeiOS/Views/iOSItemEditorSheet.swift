import RealCoffeeKit
import SwiftUI

struct iOSItemEditorSheet: View {
    @Bindable var store: VaultStore
    @Bindable private var viewModel: ItemEditorViewModel
    private let access: VaultDetailAccess?
    @State private var isGeneratorPresented = false
    @State private var showsDetails = false
    @State private var source: iOSEnvironmentSource
    private let startsWithSource: Bool
    private let importsEnvironment: Bool
    var onSaved: ((FfiVaultItem) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(
        store: VaultStore,
        mode: ItemEditorMode,
        initialFolderId: String? = nil,
        source: iOSEnvironmentSource? = nil,
        onSaved: ((FfiVaultItem) -> Void)? = nil
    ) {
        self.store = store
        access = mode.access
        mode.draft.bind(to: store)
        self.viewModel = Self.makeViewModel(mode: mode, initialFolderId: initialFolderId)
        self.onSaved = onSaved
        let isImport = iOSEnvironmentImport.isImport(mode)
        importsEnvironment = isImport
        startsWithSource = source != nil && !isImport
        _source = State(initialValue: source ?? iOSEnvironmentSource(store: store, mode: mode))
    }

    static func makeViewModel(mode: ItemEditorMode, initialFolderId: String?) -> ItemEditorViewModel {
        mode.draft.setInitialFolder(initialFolderId)
        return mode.draft
    }

    private var draftState: DraftState {
        viewModel.state(for: access, in: store)
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) {
            if source.cancel() { dismiss() }
        }
        .disabled(!source.canCancel)
    }

    var body: some View {
        ZStack {
            if draftState.showsDraft && (!startsWithSource || draftState == .current) {
                editor
            } else {
                NavigationStack {
                    List {
                        if let warning = draftState.warning {
                            Text(warning)
                        }
                        if draftState == .requiresVerification, let gate = access?.draftVerification {
                            iOSRepromptGateSection(store: store, splitViewModel: gate.model)
                                .environment(\.vaultDetailAccess, gate.access)
                                .id(gate.access.target)
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            cancelButton
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(!source.canCancel)
        .onChange(of: source.text == nil, initial: true) { _, unavailable in
            guard unavailable else { return }
            source.input?.detach()
            source.expandsNotes = false
        }
        .onChange(of: draftState, initial: true) { _, state in
            if !state.showsDraft { isGeneratorPresented = false }
            if state != .current { showsDetails = false }
            if state == .expired, !viewModel.isClosed {
                source.close()
                dismiss()
            }
        }
        .onDisappear {
            if !isGeneratorPresented && !showsDetails && !source.expandsNotes { source.close() }
        }
    }

    private func save() {
        if viewModel.cipherType == .secureNote {
            source.submit(onSaved: onSaved) { dismiss() }
        } else {
            viewModel.submitSave(access: access, store: store, onSaved: onSaved) { dismiss() }
        }
    }

    private var editor: some View {
        NavigationStack {
            Group {
                if startsWithSource {
                    VStack(spacing: iOSLayout.controlGap) {
                        iOSEnvironmentInput(source: source)
                        if let error = viewModel.errorMessage {
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(.red)
                        }
                    }
                } else {
                    form
                }
            }
            .disabled(viewModel.isSaving || source.submitting)
            .onChange(of: viewModel.editFingerprint) { _, _ in
                store.recordUserActivity()
            }
            .navigationTitle(startsWithSource ? "Edit Source" : navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    cancelButton
                }
                if startsWithSource {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Details") {
                            guard source.isEditable else { return }
                            showsDetails = true
                        }
                        .disabled(!source.isEditable)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(draftState != .current || viewModel.isSaving || source.submitting)
                }
            }
            .sheet(isPresented: $showsDetails) {
                NavigationStack {
                    if source.isEditable {
                        form
                            .navigationTitle("Item Details")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { showsDetails = false }
                                }
                            }
                    }
                }
            }
            .fullScreenCover(isPresented: $source.expandsNotes) {
                NavigationStack {
                    if source.text != nil {
                        iOSEnvironmentInput(source: source, expanded: true)
                            .navigationTitle("Edit Source")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { source.expandsNotes = false }
                                }
                            }
                    }
                }
            }
            .sheet(isPresented: $isGeneratorPresented) {
                iOSGeneratorView(store: store) { generated in
                    viewModel.loginPassword = generated
                }
            }
        }
    }

    private var form: some View {
        Form {
            if let warning = draftState.warning {
                Text(warning)
                    .foregroundStyle(.orange)
            }
            Section("General") {
                if !viewModel.isEditing && !viewModel.isApiCredential && !importsEnvironment {
                    Picker("Type", selection: $viewModel.cipherType) {
                        Text("Login").tag(FfiCipherType.login)
                        Text("Card").tag(FfiCipherType.card)
                        Text("Identity").tag(FfiCipherType.identity)
                        Text("Secure Note").tag(FfiCipherType.secureNote)
                        Text("SSH Key").tag(FfiCipherType.sshKey)
                    }
                }
                TextField("Name", text: $viewModel.name)
                    .accessibilityLabel("Name")
                Picker("Folder", selection: $viewModel.folderId) {
                    Text("No Folder").tag(String?.none)
                    ForEach(store.folders, id: \.id) { folder in
                        Text(folder.name).tag(String?.some(folder.id))
                    }
                }
                Toggle("Favorite", isOn: $viewModel.favorite)
                Toggle("Master password reprompt", isOn: $viewModel.reprompt)
            }

            switch viewModel.cipherType {
            case .login where viewModel.isApiCredential:
                apiCredentialSection
            case .login:
                loginSections
            case .card:
                cardSection
            case .identity:
                identitySections
            case .sshKey:
                if !viewModel.isEditing {
                    sshKeySection
                }
            case .secureNote, .other:
                EmptyView()
            }

            customFieldsSection

            if !startsWithSource {
                Section("Notes") {
                    if viewModel.cipherType == .secureNote {
                        if importsEnvironment, !source.expandsNotes, analyzeDotenv(source: viewModel.notes).kind != .complete {
                            Text("Correct the assignments to use environment features, or save the text as an ordinary Secure Note.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        if !source.expandsNotes, source.text != nil {
                            iOSEnvironmentInput(source: source)
                                .frame(minHeight: 172)
                            Button("Edit Source") {
                                guard source.isEditable else { return }
                                source.expandsNotes = true
                            }
                        }
                    } else {
                        TextEditor(text: $viewModel.notes)
                            .frame(minHeight: 90)
                    }
                }
            }

            if let errorMessage = viewModel.errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    @ViewBuilder
    private var loginSections: some View {
        Section("Login Credentials") {
            TextField("Username", text: $viewModel.loginUsername)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            HStack {
                SecureField("Password", text: $viewModel.loginPassword)
                Button {
                    isGeneratorPresented = true
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .accessibilityLabel("Generate Password")
                .buttonStyle(.borderless)
            }
            TextField("TOTP Secret or otpauth:// URI", text: $viewModel.loginTotp)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        Section("Websites") {
            ForEach($viewModel.loginUris) { $entry in
                HStack {
                    TextField("https://example.com", text: $entry.uri)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(role: .destructive) {
                        viewModel.removeLoginUri(id: entry.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button("Add Website") {
                viewModel.addLoginUri()
            }
        }
    }

    private var navigationTitle: String {
        if importsEnvironment { return "New Secure Note" }
        if viewModel.isEditing {
            return "Edit Item"
        }
        return viewModel.isApiCredential ? "New API Credential" : "New Item"
    }

    @ViewBuilder
    private var apiCredentialSection: some View {
        Section("API Credential") {
            HStack {
                SecureField("Credential", text: $viewModel.loginPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    isGeneratorPresented = true
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .accessibilityLabel("Generate Password")
                .buttonStyle(.borderless)
            }
            TextField("Key ID", text: $viewModel.loginUsername)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            ForEach($viewModel.loginUris) { $entry in
                HStack {
                    TextField(text: $entry.uri, prompt: Text(verbatim: "https://api.example.com")) {
                        Text("Endpoint")
                    }
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    Button(role: .destructive) {
                        viewModel.removeLoginUri(id: entry.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button("Add Endpoint") {
                viewModel.addLoginUri()
            }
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
            if viewModel.sshPrivateKey.isEmpty {
                SecureField(
                    "Private Key",
                    text: Binding(
                        get: { viewModel.sshPrivateKey },
                        set: { viewModel.setSshPrivateKey($0) }
                    )
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } else {
                HStack {
                    LabeledContent("Private Key") {
                        Text(String(repeating: "\u{2022}", count: 12))
                            .lineLimit(1)
                    }
                    Button("Clear") {
                        viewModel.setSshPrivateKey("")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button("Generate") {
                viewModel.generateSshKey()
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
                    .keyboardType(.numberPad)
                if let brand = viewModel.detectedCardBrand {
                    Text(brand)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, iOSLayout.controlGap)
                        .padding(.vertical, iOSLayout.textGap)
                        .background(.quaternary, in: Capsule())
                }
            }
            TextField("Expiration Month (MM)", text: $viewModel.cardExpMonth)
                .keyboardType(.numberPad)
            TextField("Expiration Year (YYYY)", text: $viewModel.cardExpYear)
                .keyboardType(.numberPad)
            SecureField("Security Code", text: $viewModel.cardCode)
                .keyboardType(.numberPad)
        }
    }

    @ViewBuilder
    private var identitySections: some View {
        Section("Personal") {
            TextField("Title", text: $viewModel.identityTitle)
            TextField("First Name", text: $viewModel.identityFirstName)
            TextField("Middle Name", text: $viewModel.identityMiddleName)
            TextField("Last Name", text: $viewModel.identityLastName)
            TextField("Username", text: $viewModel.identityUsername)
                .textInputAutocapitalization(.never)
            TextField("Company", text: $viewModel.identityCompany)
        }
        Section("Contact & Address") {
            TextField("Email", text: $viewModel.identityEmail)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
            TextField("Phone", text: $viewModel.identityPhone)
                .keyboardType(.phonePad)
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
            SecureField("Passport Number", text: $viewModel.identityPassportNumber)
            SecureField("License Number", text: $viewModel.identityLicenseNumber)
        }
    }

    private var customFieldsSection: some View {
        Section("Custom Fields") {
            ForEach($viewModel.customFields) { $field in
                VStack(alignment: .leading, spacing: iOSLayout.controlGap) {
                    TextField("Field name", text: $field.name)
                    if field.fieldType == .hidden {
                        SecureField("Value", text: $field.value)
                    } else {
                        TextField("Value", text: $field.value)
                    }
                    HStack {
                        if field.fieldType == .text || field.fieldType == .hidden || field.fieldType == .boolean {
                            Picker("Type", selection: $field.fieldType) {
                                Text("Text").tag(FfiFieldType.text)
                                Text("Hidden").tag(FfiFieldType.hidden)
                                Text("Boolean").tag(FfiFieldType.boolean)
                            }
                        } else {
                            Text("Preserved")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) {
                            viewModel.removeCustomField(id: field.id)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Button("Add Text Field") {
                viewModel.addCustomField(secret: false)
            }
            Button("Add Hidden Field") {
                viewModel.addCustomField(secret: true)
            }
        }
    }
}
