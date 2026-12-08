import RealCoffeeKit
import SwiftUI

struct ApiKeyEditorSheet: View {
    @Bindable var store: VaultStore
    @State private var viewModel: ApiKeyNoteFormViewModel
    @State private var isGeneratorPresented = false
    var onSaved: ((FfiVaultItem) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(
        store: VaultStore,
        initialFolderId: String? = nil,
        onSaved: ((FfiVaultItem) -> Void)? = nil
    ) {
        self.store = store
        self._viewModel = State(initialValue: ApiKeyNoteFormViewModel(folderId: initialFolderId))
        self.onSaved = onSaved
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("New API Key")
                    .font(.title2.weight(.semibold))
                Spacer()
            }
            .padding(20)

            Divider()

            Form {
                Section("API Key") {
                    TextField("Name (e.g. OpenAI Production)", text: $viewModel.name)
                    TextField("Credential field name", text: $viewModel.credentialFieldName)
                    HStack {
                        SecureField("Secret token or key", text: $viewModel.credential)
                        Button {
                            isGeneratorPresented = true
                        } label: {
                            Image(systemName: "wand.and.stars")
                        }
                        .help("Generate Secret")
                    }
                    folderPicker(selection: $viewModel.folderId)
                    Toggle("Favorite", isOn: $viewModel.favorite)
                }

                Section {
                    ForEach($viewModel.extraFields) { $field in
                        HStack(spacing: 8) {
                            TextField("Field name", text: $field.name)
                            if field.secret {
                                SecureField("Value", text: $field.value)
                            } else {
                                TextField("Value", text: $field.value)
                            }
                            Toggle("Secret", isOn: $field.secret)
                                .toggleStyle(.checkbox)
                            Button(role: .destructive) {
                                viewModel.removeExtraField(id: field.id)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button("Add Field") {
                        viewModel.addExtraField()
                    }
                } header: {
                    Text("Extra Fields")
                }

                Section("Notes") {
                    TextEditor(text: $viewModel.notes)
                        .frame(minHeight: 80)
                }
            }
            .formStyle(.grouped)

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            Divider()

            HStack {
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Spacer()
                Button("Save") {
                    Task {
                        if let created = await viewModel.save(store: store) {
                            onSaved?(created)
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isSaving)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 520, height: 540)
        .sheet(isPresented: $isGeneratorPresented) {
            GeneratorView(store: store) { generated in
                viewModel.credential = generated
            }
        }
    }

    private func folderPicker(selection: Binding<String?>) -> some View {
        Picker("Folder", selection: selection) {
            Text("No Folder").tag(String?.none)
            ForEach(store.folders, id: \.id) { folder in
                Text(folder.name).tag(String?.some(folder.id))
            }
        }
    }
}

struct ItemEditorSheet: View {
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
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(viewModel.isEditing ? "Edit Item" : "New Item")
                    .font(.title2.weight(.semibold))
                Spacer()
            }
            .padding(20)

            Divider()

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
                    Toggle("Master password reprompt", isOn: $viewModel.reprompt)
                }

                switch viewModel.cipherType {
                case .login:
                    loginSection
                case .card:
                    cardSection
                case .identity:
                    identitySection
                case .secureNote, .sshKey, .other:
                    EmptyView()
                }

                customFieldsSection

                Section("Notes") {
                    TextEditor(text: $viewModel.notes)
                        .frame(minHeight: 80)
                }
            }
            .formStyle(.grouped)

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            Divider()

            HStack {
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Spacer()
                Button("Save") {
                    Task {
                        if let saved = await viewModel.save(store: store) {
                            onSaved?(saved)
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isSaving)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 560, height: 600)
        .sheet(isPresented: $isGeneratorPresented) {
            GeneratorView(store: store) { generated in
                viewModel.loginPassword = generated
            }
        }
    }

    @ViewBuilder
    private var loginSection: some View {
        Section("Login Credentials") {
            TextField("Username", text: $viewModel.loginUsername)
            HStack {
                SecureField("Password", text: $viewModel.loginPassword)
                Button {
                    isGeneratorPresented = true
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .help("Generate Password")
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
            Button("Add URI") {
                viewModel.addLoginUri()
            }
        }
    }

    private var cardSection: some View {
        Section("Card Details") {
            TextField("Cardholder Name", text: $viewModel.cardholderName)
            TextField("Brand", text: $viewModel.cardBrand)
            SecureField("Card Number", text: $viewModel.cardNumber)
            TextField("Expiration Month (MM)", text: $viewModel.cardExpMonth)
            TextField("Expiration Year (YYYY)", text: $viewModel.cardExpYear)
            SecureField("Security Code", text: $viewModel.cardCode)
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
                SecureField("Passport Number", text: $viewModel.identityPassportNumber)
                SecureField("License Number", text: $viewModel.identityLicenseNumber)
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
                    viewModel.addCustomField(secret: false)
                }
                Button("Add Hidden Field") {
                    viewModel.addCustomField(secret: true)
                }
            }
        }
    }
}
