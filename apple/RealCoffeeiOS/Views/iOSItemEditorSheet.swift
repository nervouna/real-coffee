import RealCoffeeKit
import SwiftUI

struct iOSApiKeyEditorSheet: View {
    @Bindable var store: VaultStore
    @State private var viewModel: StructuredApiKeyEditorViewModel
    @State private var isGeneratorPresented = false
    var onSaved: ((FfiVaultItem) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(
        store: VaultStore,
        initialFolderId: String? = nil,
        onSaved: ((FfiVaultItem) -> Void)? = nil
    ) {
        self.store = store
        self._viewModel = State(
            initialValue: StructuredApiKeyEditorViewModel(folderId: initialFolderId)
        )
        self.onSaved = onSaved
    }

    init(
        store: VaultStore,
        existingItem: FfiVaultItem,
        extracted: FfiApiKeyNote?,
        onSaved: ((FfiVaultItem) -> Void)? = nil
    ) {
        self.store = store
        self._viewModel = State(
            initialValue: StructuredApiKeyEditorViewModel(editing: existingItem, extracted: extracted)
        )
        self.onSaved = onSaved
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("General") {
                    TextField("Name (e.g. OpenAI Production)", text: $viewModel.name)
                    Picker("Folder", selection: $viewModel.folderId) {
                        Text("No Folder").tag(String?.none)
                        ForEach(store.folders, id: \.id) { folder in
                            Text(folder.name).tag(String?.some(folder.id))
                        }
                    }
                    Toggle("Favorite", isOn: $viewModel.favorite)
                }

                Section("API Key Details") {
                    TextField("provider (e.g. OpenAI)", text: $viewModel.provider)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("env (e.g. production)", text: $viewModel.env)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        SecureField("api_key", text: $viewModel.apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            isGeneratorPresented = true
                        } label: {
                            Image(systemName: "wand.and.stars")
                        }
                        .buttonStyle(.borderless)
                    }
                    TextField("base_url (e.g. https://api.openai.com/v1)", text: $viewModel.baseUrl)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("scopes", text: $viewModel.scopes)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("expires_at (e.g. 2027-01-01)", text: $viewModel.expiresAt)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Extra Fields") {
                    ForEach($viewModel.extraFields) { $field in
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Field name", text: $field.name)
                                .textInputAutocapitalization(.never)
                            if field.secret {
                                SecureField("Value", text: $field.value)
                            } else {
                                TextField("Value", text: $field.value)
                            }
                            HStack {
                                Toggle("Secret", isOn: $field.secret)
                                Button("Remove", role: .destructive) {
                                    viewModel.removeExtraField(id: field.id)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    Button("Add Field") {
                        viewModel.addExtraField()
                    }
                }

                Section("Notes") {
                    TextEditor(text: $viewModel.notes)
                        .frame(minHeight: 90)
                }

                if let errorMessage = viewModel.errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }
            .onChange(of: viewModel.editFingerprint) { _, _ in
                store.recordUserActivity()
            }
            .navigationTitle(viewModel.isEditing ? "Edit API Key" : "New API Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if let saved = await viewModel.save(store: store) {
                                onSaved?(saved)
                                dismiss()
                            }
                        }
                    }
                    .disabled(viewModel.isSaving)
                }
            }
            .sheet(isPresented: $isGeneratorPresented) {
                iOSGeneratorView(store: store) { generated in
                    viewModel.apiKey = generated
                }
            }
        }
    }
}

struct iOSItemEditorSheet: View {
    @Bindable var store: VaultStore
    @State private var viewModel: ItemEditorViewModel
    @State private var isGeneratorPresented = false
    var onSaved: ((FfiVaultItem) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(
        store: VaultStore,
        mode: ItemEditorMode,
        initialFolderId: String? = nil,
        onSaved: ((FfiVaultItem) -> Void)? = nil
    ) {
        self.store = store
        switch mode {
        case .create(let cipherType):
            self._viewModel = State(
                initialValue: ItemEditorViewModel(creating: cipherType, folderId: initialFolderId)
            )
        case .edit(let item):
            self._viewModel = State(initialValue: ItemEditorViewModel(editing: item))
        }
        self.onSaved = onSaved
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("General") {
                    if !viewModel.isEditing {
                        Picker("Type", selection: $viewModel.cipherType) {
                            Text("Login").tag(FfiCipherType.login)
                            Text("Card").tag(FfiCipherType.card)
                            Text("Identity").tag(FfiCipherType.identity)
                            Text("Secure Note").tag(FfiCipherType.secureNote)
                        }
                    }
                    TextField("Name", text: $viewModel.name)
                    Picker("Folder", selection: $viewModel.folderId) {
                        Text("No Folder").tag(String?.none)
                        ForEach(store.folders, id: \.id) { folder in
                            Text(folder.name).tag(String?.some(folder.id))
                        }
                    }
                    Toggle("Favorite", isOn: $viewModel.favorite)
                }

                switch viewModel.cipherType {
                case .login:
                    loginSections
                case .card:
                    cardSection
                case .identity:
                    identitySections
                case .secureNote, .sshKey, .other:
                    EmptyView()
                }

                customFieldsSection

                Section("Notes") {
                    TextEditor(text: $viewModel.notes)
                        .frame(minHeight: 90)
                }

                if let errorMessage = viewModel.errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }
            .onChange(of: viewModel.editFingerprint) { _, _ in
                store.recordUserActivity()
            }
            .navigationTitle(viewModel.isEditing ? "Edit Item" : "New Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if let saved = await viewModel.save(store: store) {
                                onSaved?(saved)
                                dismiss()
                            }
                        }
                    }
                    .disabled(viewModel.isSaving)
                }
            }
            .sheet(isPresented: $isGeneratorPresented) {
                iOSGeneratorView(store: store) { generated in
                    viewModel.loginPassword = generated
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

    private var cardSection: some View {
        Section("Card Details") {
            TextField("Cardholder Name", text: $viewModel.cardholderName)
            TextField("Brand", text: $viewModel.cardBrand)
            SecureField("Card Number", text: $viewModel.cardNumber)
                .keyboardType(.numberPad)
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
                VStack(alignment: .leading, spacing: 8) {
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
