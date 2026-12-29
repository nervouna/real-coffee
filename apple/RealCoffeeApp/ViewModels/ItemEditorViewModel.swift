import Foundation
import Observation
import RealCoffeeKit

struct EditableLoginUri: Identifiable, Equatable {
    let id: UUID
    var uri: String
    var matchType: UInt8?
    fileprivate let sourceIndex: Int?

    init(id: UUID = UUID(), uri: String = "", matchType: UInt8? = nil) {
        self.id = id
        self.uri = uri
        self.matchType = matchType
        sourceIndex = nil
    }

    fileprivate init(entry: FfiVaultLoginUri, index: Int) {
        id = UUID()
        uri = entry.uri ?? ""
        matchType = entry.matchType
        sourceIndex = index
    }
}

struct EditableCustomField: Identifiable, Equatable {
    let id: UUID
    var name: String
    var fieldType: FfiFieldType
    var value: String
    var linkedId: UInt32?
    fileprivate let sourceIndex: Int?

    init(
        id: UUID = UUID(),
        name: String = "",
        fieldType: FfiFieldType = .text,
        value: String = "",
        linkedId: UInt32? = nil
    ) {
        self.id = id
        self.name = name
        self.fieldType = fieldType
        self.value = value
        self.linkedId = linkedId
        sourceIndex = nil
    }

    fileprivate init(field: FfiVaultField, index: Int) {
        id = UUID()
        name = field.name ?? ""
        fieldType = field.fieldType
        value = field.value ?? ""
        linkedId = field.linkedId
        sourceIndex = index
    }

    fileprivate func unchangedField(in item: FfiVaultItem?) -> FfiVaultField? {
        guard let sourceIndex, let item, item.fields.indices.contains(sourceIndex) else { return nil }
        let original = item.fields[sourceIndex]
        guard fieldType == original.fieldType, linkedId == original.linkedId,
              name.utf8.elementsEqual((original.name ?? "").utf8),
              value.utf8.elementsEqual((original.value ?? "").utf8)
        else { return nil }
        return original
    }
}

private struct EditedRow<Value> {
    let value: Value
    let source: UInt32?

    init(_ value: Value, sourceIndex: Int?) {
        self.value = value
        source = sourceIndex.map { UInt32($0) }
    }
}

struct HiddenField: Equatable {
    let index: Int
    let field: FfiVaultField
}

enum DraftState: Equatable {
    case current, changed, requiresVerification, unavailable, expired

    var showsDraft: Bool {
        self == .current || self == .changed
    }

    var warning: String? {
        switch self {
        case .changed:
            "This item changed. Closing will discard your unsaved edits. Reopen the item to make changes."
        case .requiresVerification:
            "This item changed. Verify again to view your draft."
        case .unavailable:
            "The original item is unavailable. Your draft is hidden. Cancel to discard it."
        case .current, .expired:
            nil
        }
    }
}

@MainActor
@Observable
final class ItemEditorViewModel {
    let existingItem: FfiVaultItem?
    let isApiCredential: Bool
    var expiry: String?
    private let initialExpiry: String?
    private let hiddenFields: [HiddenField]
    private let expiresHiddenIndex: Int?
    var cipherType: FfiCipherType {
        didSet {
            if oldValue == .sshKey, cipherType != .sshKey {
                clearSshKey()
            }
        }
    }

    var name: String = ""
    var folderId: String?
    var favorite: Bool = false
    var reprompt: Bool = false
    var notes: String = ""
    var customFields: [EditableCustomField] = []

    var loginUsername: String = ""
    var loginPassword: String = ""
    var loginTotp: String = ""
    var loginUris: [EditableLoginUri] = []

    var cardholderName: String = ""
    var cardNumber: String = ""
    var cardExpMonth: String = ""
    var cardExpYear: String = ""
    var cardCode: String = ""

    var identityTitle: String = ""
    var identityFirstName: String = ""
    var identityMiddleName: String = ""
    var identityLastName: String = ""
    var identityUsername: String = ""
    var identityCompany: String = ""
    var identityEmail: String = ""
    var identityPhone: String = ""
    var identityAddress1: String = ""
    var identityAddress2: String = ""
    var identityAddress3: String = ""
    var identityCity: String = ""
    var identityState: String = ""
    var identityPostalCode: String = ""
    var identityCountry: String = ""
    var identitySsn: String = ""
    var identityPassportNumber: String = ""
    var identityLicenseNumber: String = ""

    private(set) var sshPrivateKey: String = ""
    private(set) var sshMaterial: FfiSshKeyMaterial?
    private(set) var sshKeyError: String?

    var isSaving: Bool = false
    var errorMessage: String?
    @ObservationIgnored private weak var draftStore: VaultStore?
    @ObservationIgnored private var draftSession: UInt64?
    @ObservationIgnored private var sessionReplaced = false
    @ObservationIgnored private var didSetInitialFolder = false
    @ObservationIgnored private var saveGeneration: UInt64 = 0
    @ObservationIgnored private(set) var isClosed = false

    func bind(to store: VaultStore) {
        if let draftSession {
            if draftStore !== store || draftSession != store.sessionEpoch {
                sessionReplaced = true
            }
            return
        }
        draftStore = store
        draftSession = store.sessionEpoch
    }

    func setInitialFolder(_ id: String?) {
        guard !isEditing, !didSetInitialFolder else { return }
        didSetInitialFolder = true
        folderId = id
    }

    init(creating cipherType: FfiCipherType, folderId: String? = nil) {
        self.existingItem = nil
        self.isApiCredential = false
        self.initialExpiry = nil
        self.hiddenFields = []
        self.expiresHiddenIndex = nil
        self.cipherType = cipherType
        self.folderId = folderId
        if cipherType == .login {
            self.loginUris = [EditableLoginUri()]
        }
    }

    init(creatingApiCredential folderId: String? = nil) {
        self.existingItem = nil
        self.isApiCredential = true
        self.initialExpiry = nil
        self.hiddenFields = []
        self.expiresHiddenIndex = nil
        self.cipherType = .login
        self.folderId = folderId
        self.loginUris = [EditableLoginUri()]
    }

    init(editing item: FfiVaultItem, managesExpiry: Bool = true) {
        self.existingItem = item
        self.isApiCredential = item.isApiCredential
        self.initialExpiry = item.isApiCredential && managesExpiry ? item.apiCredentialExpiry : nil
        self.expiry = self.initialExpiry
        var hidden: [HiddenField] = []
        var shown: [Int] = []
        var expiresIndex: Int?
        if item.isApiCredential {
            let expiresSource = managesExpiry ? item.fields.firstIndex(where: Self.isExpiresField) : nil
            for (index, field) in item.fields.enumerated() {
                if Self.isMarkerField(field) {
                    hidden.append(HiddenField(index: index, field: field))
                } else if index == expiresSource {
                    expiresIndex = hidden.count
                    hidden.append(HiddenField(index: index, field: field))
                } else {
                    shown.append(index)
                }
            }
        } else {
            shown = Array(item.fields.indices)
        }
        self.hiddenFields = hidden
        self.expiresHiddenIndex = expiresIndex
        self.cipherType = item.cipherType
        self.name = item.name
        self.folderId = item.folderId
        self.favorite = item.favorite
        self.reprompt = (item.reprompt ?? 0) != 0
        self.notes = item.notes ?? ""
        self.customFields = shown.map { EditableCustomField(field: item.fields[$0], index: $0) }

        if let login = item.login {
            self.loginUsername = login.username ?? ""
            self.loginPassword = login.password ?? ""
            self.loginTotp = login.totp ?? ""
            self.loginUris = login.uris.enumerated().map { index, entry in
                EditableLoginUri(entry: entry, index: index)
            }
        }

        if let card = item.card {
            self.cardholderName = card.cardholderName ?? ""
            self.cardNumber = card.number ?? ""
            self.cardExpMonth = card.expMonth ?? ""
            self.cardExpYear = card.expYear ?? ""
            self.cardCode = card.code ?? ""
        }

        if let identity = item.identity {
            self.identityTitle = identity.title ?? ""
            self.identityFirstName = identity.firstName ?? ""
            self.identityMiddleName = identity.middleName ?? ""
            self.identityLastName = identity.lastName ?? ""
            self.identityUsername = identity.username ?? ""
            self.identityCompany = identity.company ?? ""
            self.identityEmail = identity.email ?? ""
            self.identityPhone = identity.phone ?? ""
            self.identityAddress1 = identity.address1 ?? ""
            self.identityAddress2 = identity.address2 ?? ""
            self.identityAddress3 = identity.address3 ?? ""
            self.identityCity = identity.city ?? ""
            self.identityState = identity.state ?? ""
            self.identityPostalCode = identity.postalCode ?? ""
            self.identityCountry = identity.country ?? ""
            self.identitySsn = identity.ssn ?? ""
            self.identityPassportNumber = identity.passportNumber ?? ""
            self.identityLicenseNumber = identity.licenseNumber ?? ""
        }
    }

    private nonisolated static func isMarkerField(_ field: FfiVaultField) -> Bool {
        field.name == ApiCredentialPresentation.markerFieldName && field.fieldType == .text
    }

    private nonisolated static func isExpiresField(_ field: FfiVaultField) -> Bool {
        field.fieldType == .text
            && field.name?.caseInsensitiveCompare(ApiCredentialPresentation.expiresFieldName) == .orderedSame
    }

    private nonisolated static func isNamedExpires(_ field: FfiVaultField) -> Bool {
        field.name?.caseInsensitiveCompare(ApiCredentialPresentation.expiresFieldName) == .orderedSame
    }

    private func addsSecondExpiresField(_ fields: [FfiVaultField]) -> Bool {
        let keepsExpires = expiry != nil || (expiresHiddenIndex != nil && expiry == initialExpiry)
        guard isApiCredential, keepsExpires else {
            return false
        }
        let before = existingItem?.fields.filter(Self.isNamedExpires).count ?? 0
        return fields.filter(Self.isNamedExpires).count > max(before, 1)
    }

    private static let duplicateExpiresMessage = "Remove or rename the custom field named Expires to set an expiry."

    nonisolated static func expiryDate(from value: String) -> Date? {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard value.count == 10, parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else {
            return nil
        }
        let calendar = Calendar(identifier: .gregorian)
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components) else {
            return nil
        }
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == year, back.month == month, back.day == day else {
            return nil
        }
        return date
    }

    nonisolated static func expiryString(from date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    var isEditing: Bool {
        existingItem != nil
    }

    var sshPublicKey: String? {
        sshMaterial?.publicKey
    }

    var sshFingerprint: String? {
        sshMaterial?.fingerprint
    }

    var canSave: Bool {
        guard !isEditing, cipherType == .sshKey else {
            return true
        }
        return sshMaterial != nil
    }

    func generateSshKey() {
        do {
            let material = try RealCoffeeCore.generateSshKey()
            sshPrivateKey = material.privateKey
            sshMaterial = material
            sshKeyError = nil
        } catch {
            clearSshKey()
            sshKeyError = AuthViewModel.describeError(error)
        }
    }

    func setSshPrivateKey(_ value: String) {
        sshPrivateKey = value
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sshMaterial = nil
            sshKeyError = nil
            return
        }
        do {
            sshMaterial = try RealCoffeeCore.importSshKey(privateKey: Self.restoringPemLineBreaks(value))
            sshKeyError = nil
        } catch {
            sshMaterial = nil
            sshKeyError = AuthViewModel.describeError(error)
        }
    }

    nonisolated static func restoringPemLineBreaks(_ value: String) -> String {
        let header = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let footer = "-----END OPENSSH PRIVATE KEY-----"
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(header), trimmed.hasSuffix(footer) else {
            return value
        }
        let body = trimmed.dropFirst(header.count).dropLast(footer.count).filter { !$0.isWhitespace }
        var lines = [header]
        var index = body.startIndex
        while index < body.endIndex {
            let end = body.index(index, offsetBy: 70, limitedBy: body.endIndex) ?? body.endIndex
            lines.append(String(body[index..<end]))
            index = end
        }
        lines.append(footer)
        return lines.joined(separator: "\n")
    }

    func clearSshKey() {
        sshPrivateKey = ""
        sshMaterial = nil
        sshKeyError = nil
    }

    func cancel() {
        guard !isClosed else { return }
        isClosed = true
        invalidatePendingSave()
        notes = ""
        clearSshKey()
    }

    func invalidatePendingSave() {
        saveGeneration &+= 1
    }

    var editFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(cipherType.hashValue)
        hasher.combine(name)
        hasher.combine(folderId)
        hasher.combine(favorite)
        hasher.combine(reprompt)
        hasher.combine(notes)
        hasher.combine(expiry)
        for field in customFields {
            hasher.combine(field.id)
            hasher.combine(field.name)
            hasher.combine(field.value)
            hasher.combine(String(describing: field.fieldType))
        }
        hasher.combine(loginUsername)
        hasher.combine(loginPassword)
        hasher.combine(loginTotp)
        for uri in loginUris {
            hasher.combine(uri.id)
            hasher.combine(uri.uri)
            hasher.combine(uri.matchType)
        }
        hasher.combine(cardholderName)
        hasher.combine(cardNumber)
        hasher.combine(cardExpMonth)
        hasher.combine(cardExpYear)
        hasher.combine(cardCode)
        hasher.combine(identityTitle)
        hasher.combine(identityFirstName)
        hasher.combine(identityMiddleName)
        hasher.combine(identityLastName)
        hasher.combine(identityUsername)
        hasher.combine(identityCompany)
        hasher.combine(identityEmail)
        hasher.combine(identityPhone)
        hasher.combine(identityAddress1)
        hasher.combine(identityAddress2)
        hasher.combine(identityAddress3)
        hasher.combine(identityCity)
        hasher.combine(identityState)
        hasher.combine(identityPostalCode)
        hasher.combine(identityCountry)
        hasher.combine(identitySsn)
        hasher.combine(identityPassportNumber)
        hasher.combine(identityLicenseNumber)
        hasher.combine(sshPrivateKey)
        return hasher.finalize()
    }

    func addLoginUri() {
        loginUris.append(EditableLoginUri())
    }

    func removeLoginUri(id: UUID) {
        loginUris.removeAll { $0.id == id }
    }

    func addCustomField(secret: Bool = false) {
        customFields.append(EditableCustomField(fieldType: secret ? .hidden : .text))
    }

    func removeCustomField(id: UUID) {
        customFields.removeAll { $0.id == id }
    }

    private func isActive(in store: VaultStore) -> Bool {
        guard !isClosed, !sessionReplaced, store.status == .unlocked else { return false }
        guard let draftSession else { return true }
        return draftStore === store && draftSession == store.sessionEpoch
    }

    func state(for access: VaultDetailAccess?, in store: VaultStore) -> DraftState {
        guard isActive(in: store) else { return .expired }
        guard let existingItem else { return .current }
        guard let access, access.target.version.itemId == existingItem.id else { return .expired }
        return access.draftState(in: store)
    }

    @discardableResult
    func submitSave(
        access: VaultDetailAccess?,
        store: VaultStore,
        onSaved: ((FfiVaultItem) -> Void)?,
        dismiss: @escaping () -> Void
    ) -> Task<Void, Never> {
        bind(to: store)
        let generation = saveGeneration
        return Task {
            guard generation == saveGeneration else { return }
            _ = await saveIfCurrent(access: access, store: store, onSaved: onSaved, dismiss: dismiss)
        }
    }

    func saveIfCurrent(
        access: VaultDetailAccess?,
        store: VaultStore,
        onSaved: ((FfiVaultItem) -> Void)? = nil,
        dismiss: (() -> Void)? = nil
    ) async -> FfiVaultItem? {
        bind(to: store)
        guard !isSaving, !Task.isCancelled, state(for: access, in: store) == .current else { return nil }
        if let existingItem {
            guard let access, store.itemVersion(matching: existingItem) == access.target.version else { return nil }
        }
        saveGeneration &+= 1
        let generation = saveGeneration
        guard let write = await saveWrite(store: store), let version = write.version,
              !Task.isCancelled, isActive(in: store), generation == saveGeneration,
              write.item.deletedDate == nil, store.itemVersion(for: write.item.id) == version
        else { return nil }
        let saved = write.item
        if let access, !access.canCompleteSave(of: saved.id, in: store) { return nil }
        onSaved?(saved)
        if isActive(in: store) {
            dismiss?()
        }
        return saved
    }

    @discardableResult
    func save(store: VaultStore) async -> FfiVaultItem? {
        await saveWrite(store: store)?.item
    }

    private func saveWrite(store: VaultStore) async -> VaultStore.ItemWrite? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Item name cannot be empty."
            return nil
        }
        guard canSave else {
            errorMessage = sshKeyError ?? "Generate or paste an SSH private key."
            return nil
        }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            if let existingItem {
                if isApiCredential, let expiry, Self.expiryDate(from: expiry) == nil {
                    errorMessage = "Expiry must be a YYYY-MM-DD date."
                    return nil
                }
                let fields = buildUpdatedFields()
                let uris = buildLoginUris()
                let updated = buildUpdatedItem(
                    from: existingItem,
                    trimmedName: trimmedName,
                    fields: fields.map(\.value),
                    uris: uris.map(\.value)
                )
                guard !addsSecondExpiresField(updated.fields) else {
                    errorMessage = Self.duplicateExpiresMessage
                    return nil
                }
                return try await store.updateEditedItem(
                    updated, fieldSources: fields.map(\.source), uriSources: uris.map(\.source)
                )
            }
            let created = try buildNewItem(trimmedName: trimmedName)
            guard !addsSecondExpiresField(created.fields) else {
                errorMessage = Self.duplicateExpiresMessage
                return nil
            }
            let write = try await store.createItemWithVersion(created)
            clearSshKey()
            return write
        } catch {
            errorMessage = AuthViewModel.describeError(error)
            return nil
        }
    }

    private var storedNotes: String? {
        if cipherType == .secureNote, isEditing || !notes.isEmpty { return notes }
        return normalizedOptional(notes)
    }

    private func normalizedOptional(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : value
    }

    private func buildCustomFields() -> [EditedRow<FfiVaultField>] {
        customFields.compactMap { field in
            if let unchanged = field.unchangedField(in: existingItem) {
                return EditedRow(unchanged, sourceIndex: field.sourceIndex)
            }
            let trimmedName = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedName.isEmpty && field.value.isEmpty {
                return nil
            }
            let updated = FfiVaultField(
                name: trimmedName.isEmpty ? nil : trimmedName,
                fieldType: field.fieldType,
                value: field.value.isEmpty ? nil : field.value,
                linkedId: field.linkedId
            )
            return EditedRow(updated, sourceIndex: field.sourceIndex)
        }
    }

    private func buildLoginUris() -> [EditedRow<FfiVaultLoginUri>] {
        let originals = existingItem?.login?.uris ?? []
        if let existingItem, existingItem.cipherType != .login {
            return originals.enumerated().map { index, entry in
                EditedRow(entry, sourceIndex: index)
            }
        }
        return loginUris.compactMap { entry in
            if let index = entry.sourceIndex, originals.indices.contains(index),
               entry.uri.utf8.elementsEqual((originals[index].uri ?? "").utf8) {
                var original = originals[index]
                original.matchType = entry.matchType
                return EditedRow(original, sourceIndex: index)
            }
            let trimmed = entry.uri.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let updated = FfiVaultLoginUri(uri: trimmed, matchType: entry.matchType)
            return EditedRow(updated, sourceIndex: entry.sourceIndex)
        }
    }

    private func buildLoginPayload(existing: FfiVaultLogin?, uris: [FfiVaultLoginUri]) -> FfiVaultLogin {
        FfiVaultLogin(
            username: normalizedOptional(loginUsername),
            password: loginPassword.isEmpty ? nil : loginPassword,
            totp: normalizedOptional(loginTotp)?.trimmingCharacters(in: .whitespacesAndNewlines),
            uris: uris,
            passwordRevisionDate: existing?.passwordRevisionDate,
            fido2Credentials: existing?.fido2Credentials ?? []
        )
    }

    nonisolated static func cardBrand(for number: String) -> String? {
        let digits = number.lazy.filter { $0.isASCII && $0.isNumber }
        let prefix = String(digits.prefix(4))
        guard let firstTwo = Int(prefix.prefix(2)),
              let firstThree = Int(prefix.prefix(3)),
              let firstFour = Int(prefix) else {
            return nil
        }
        if prefix.hasPrefix("4") {
            return "Visa"
        }
        if (51...55).contains(firstTwo) || (2221...2720).contains(firstFour) {
            return "Mastercard"
        }
        if firstTwo == 34 || firstTwo == 37 {
            return "Amex"
        }
        if firstFour == 6011 || firstTwo == 65 || (644...649).contains(firstThree) {
            return "Discover"
        }
        if (300...305).contains(firstThree) || firstTwo == 36 || firstTwo == 38 {
            return "Diners Club"
        }
        if (3528...3589).contains(firstFour) {
            return "JCB"
        }
        if [5018, 5020, 5038, 6304].contains(firstFour) {
            return "Maestro"
        }
        if firstTwo == 62 {
            return "UnionPay"
        }
        if [60, 81, 82].contains(firstTwo) {
            return "RuPay"
        }
        return nil
    }

    var detectedCardBrand: String? {
        Self.cardBrand(for: cardNumber)
    }

    private func buildCardPayload() -> FfiVaultCard {
        let original = existingItem?.card
        var brand = original?.brand
        if cardNumber != (original?.number ?? ""), let detectedCardBrand {
            brand = detectedCardBrand
        }
        return FfiVaultCard(
            cardholderName: normalizedOptional(cardholderName),
            brand: brand,
            number: normalizedOptional(cardNumber),
            expMonth: normalizedOptional(cardExpMonth),
            expYear: normalizedOptional(cardExpYear),
            code: normalizedOptional(cardCode)
        )
    }

    private func buildIdentityPayload() -> FfiVaultIdentity {
        FfiVaultIdentity(
            title: normalizedOptional(identityTitle),
            firstName: normalizedOptional(identityFirstName),
            middleName: normalizedOptional(identityMiddleName),
            lastName: normalizedOptional(identityLastName),
            address1: normalizedOptional(identityAddress1),
            address2: normalizedOptional(identityAddress2),
            address3: normalizedOptional(identityAddress3),
            city: normalizedOptional(identityCity),
            state: normalizedOptional(identityState),
            postalCode: normalizedOptional(identityPostalCode),
            country: normalizedOptional(identityCountry),
            company: normalizedOptional(identityCompany),
            email: normalizedOptional(identityEmail),
            phone: normalizedOptional(identityPhone),
            ssn: normalizedOptional(identitySsn),
            username: normalizedOptional(identityUsername),
            passportNumber: normalizedOptional(identityPassportNumber),
            licenseNumber: normalizedOptional(identityLicenseNumber)
        )
    }

    private func buildNewItem(trimmedName: String) throws -> NewFfiVaultItem {
        let fields = buildCustomFields().map(\.value)
        let uris = buildLoginUris().map(\.value)
        if isApiCredential {
            var built = try newApiCredentialItem(
                name: trimmedName,
                login: buildLoginPayload(existing: nil, uris: uris),
                expiry: expiry,
                extraFields: fields
            )
            built.folderId = folderId
            built.notes = normalizedOptional(notes)
            built.favorite = favorite
            built.reprompt = reprompt ? 1 : nil
            return built
        }
        return NewFfiVaultItem(
            organizationId: nil,
            folderId: folderId,
            cipherType: cipherType,
            name: trimmedName,
            notes: storedNotes,
            favorite: favorite,
            reprompt: reprompt ? 1 : nil,
            fields: fields,
            login: cipherType == .login ? buildLoginPayload(existing: nil, uris: uris) : nil,
            secureNote: cipherType == .secureNote ? FfiVaultSecureNote(noteType: 0) : nil,
            card: cipherType == .card ? buildCardPayload() : nil,
            identity: cipherType == .identity ? buildIdentityPayload() : nil,
            sshKey: cipherType == .sshKey ? sshMaterial : nil
        )
    }

    private func buildUpdatedFields() -> [EditedRow<FfiVaultField>] {
        var fields = buildCustomFields()
        guard isApiCredential else { return fields }
        for (index, hidden) in hiddenFields.enumerated() {
            var field = hidden.field
            if index == expiresHiddenIndex, expiry != initialExpiry {
                guard let expiry else { continue }
                field.value = expiry
            }
            let row = EditedRow(field, sourceIndex: hidden.index)
            fields.insert(row, at: min(hidden.index, fields.count))
        }
        if expiresHiddenIndex == nil, let expiry, expiry != initialExpiry {
            let field = FfiVaultField(
                name: ApiCredentialPresentation.expiresFieldName,
                fieldType: .text,
                value: expiry,
                linkedId: nil
            )
            fields.append(EditedRow(field, sourceIndex: nil))
        }
        return fields
    }

    private func buildUpdatedItem(
        from existing: FfiVaultItem,
        trimmedName: String,
        fields: [FfiVaultField],
        uris: [FfiVaultLoginUri]
    ) -> FfiVaultItem {
        let keepName = existing.cipherType == .secureNote && name.utf8.elementsEqual(existing.name.utf8)
        let sameNotes = notes.utf8.elementsEqual((existing.notes ?? "").utf8)
        return FfiVaultItem(
            id: existing.id,
            organizationId: existing.organizationId,
            folderId: folderId,
            cipherType: existing.cipherType,
            name: keepName ? existing.name : trimmedName,
            notes: sameNotes ? existing.notes : storedNotes,
            favorite: favorite,
            reprompt: reprompt == ((existing.reprompt ?? 0) != 0) ? existing.reprompt : (reprompt ? 1 : 0),
            fields: fields,
            login: existing.cipherType == .login ? buildLoginPayload(existing: existing.login, uris: uris) : existing.login,
            secureNote: existing.cipherType == .secureNote ? (existing.secureNote ?? FfiVaultSecureNote(noteType: 0)) : existing.secureNote,
            card: existing.cipherType == .card ? buildCardPayload() : existing.card,
            identity: existing.cipherType == .identity ? buildIdentityPayload() : existing.identity,
            sshKey: existing.sshKey,
            passwordHistory: existing.passwordHistory,
            collectionIds: existing.collectionIds,
            revisionDate: existing.revisionDate,
            creationDate: existing.creationDate,
            deletedDate: existing.deletedDate
        )
    }
}
