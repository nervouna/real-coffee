import Foundation
import Observation
import RealCoffeeKit

struct EditableLoginUri: Identifiable, Equatable {
    let id: UUID
    var uri: String
    var matchType: UInt8?

    init(id: UUID = UUID(), uri: String = "", matchType: UInt8? = nil) {
        self.id = id
        self.uri = uri
        self.matchType = matchType
    }
}

struct EditableCustomField: Identifiable, Equatable {
    let id: UUID
    var name: String
    var fieldType: FfiFieldType
    var value: String
    var linkedId: UInt32?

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
    }
}

@MainActor
@Observable
final class ItemEditorViewModel {
    let existingItem: FfiVaultItem?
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
    var cardBrand: String = ""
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

    init(creating cipherType: FfiCipherType, folderId: String? = nil) {
        self.existingItem = nil
        self.cipherType = cipherType
        self.folderId = folderId
        if cipherType == .login {
            self.loginUris = [EditableLoginUri()]
        }
    }

    init(editing item: FfiVaultItem) {
        self.existingItem = item
        self.cipherType = item.cipherType
        self.name = item.name
        self.folderId = item.folderId
        self.favorite = item.favorite
        self.reprompt = (item.reprompt ?? 0) != 0
        self.notes = item.notes ?? ""
        self.customFields = item.fields.map {
            EditableCustomField(
                name: $0.name ?? "",
                fieldType: $0.fieldType,
                value: $0.value ?? "",
                linkedId: $0.linkedId
            )
        }

        if let login = item.login {
            self.loginUsername = login.username ?? ""
            self.loginPassword = login.password ?? ""
            self.loginTotp = login.totp ?? ""
            self.loginUris = login.uris.map {
                EditableLoginUri(uri: $0.uri ?? "", matchType: $0.matchType)
            }
        }

        if let card = item.card {
            self.cardholderName = card.cardholderName ?? ""
            self.cardBrand = card.brand ?? ""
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
        clearSshKey()
    }

    var editFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(cipherType.hashValue)
        hasher.combine(name)
        hasher.combine(folderId)
        hasher.combine(favorite)
        hasher.combine(reprompt)
        hasher.combine(notes)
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
        hasher.combine(cardBrand)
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

    @discardableResult
    func save(store: VaultStore) async -> FfiVaultItem? {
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
                let updated = buildUpdatedItem(from: existingItem, trimmedName: trimmedName)
                return try await store.updateItem(updated)
            }
            let created = buildNewItem(trimmedName: trimmedName)
            let item = try await store.createItem(created)
            clearSshKey()
            return item
        } catch {
            errorMessage = AuthViewModel.describeError(error)
            return nil
        }
    }

    private func normalizedOptional(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : value
    }

    private func buildCustomFields() -> [FfiVaultField] {
        customFields.compactMap { field in
            let trimmedName = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedName.isEmpty && field.value.isEmpty {
                return nil
            }
            return FfiVaultField(
                name: trimmedName.isEmpty ? nil : trimmedName,
                fieldType: field.fieldType,
                value: field.value.isEmpty ? nil : field.value,
                linkedId: field.linkedId
            )
        }
    }

    private func buildLoginPayload(existing: FfiVaultLogin?) -> FfiVaultLogin {
        let uris = loginUris.compactMap { entry -> FfiVaultLoginUri? in
            let trimmed = entry.uri.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return nil
            }
            return FfiVaultLoginUri(uri: trimmed, matchType: entry.matchType)
        }
        return FfiVaultLogin(
            username: normalizedOptional(loginUsername),
            password: loginPassword.isEmpty ? nil : loginPassword,
            totp: normalizedOptional(loginTotp)?.trimmingCharacters(in: .whitespacesAndNewlines),
            uris: uris,
            passwordRevisionDate: existing?.passwordRevisionDate,
            fido2Credentials: existing?.fido2Credentials ?? []
        )
    }

    private func buildCardPayload() -> FfiVaultCard {
        FfiVaultCard(
            cardholderName: normalizedOptional(cardholderName),
            brand: normalizedOptional(cardBrand),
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

    private func buildNewItem(trimmedName: String) -> NewFfiVaultItem {
        NewFfiVaultItem(
            organizationId: nil,
            folderId: folderId,
            cipherType: cipherType,
            name: trimmedName,
            notes: normalizedOptional(notes),
            favorite: favorite,
            reprompt: reprompt ? 1 : nil,
            fields: buildCustomFields(),
            login: cipherType == .login ? buildLoginPayload(existing: nil) : nil,
            secureNote: cipherType == .secureNote ? FfiVaultSecureNote(noteType: 0) : nil,
            card: cipherType == .card ? buildCardPayload() : nil,
            identity: cipherType == .identity ? buildIdentityPayload() : nil,
            sshKey: cipherType == .sshKey ? sshMaterial : nil
        )
    }

    private func buildUpdatedItem(from existing: FfiVaultItem, trimmedName: String) -> FfiVaultItem {
        FfiVaultItem(
            id: existing.id,
            organizationId: existing.organizationId,
            folderId: folderId,
            cipherType: existing.cipherType,
            name: trimmedName,
            notes: normalizedOptional(notes),
            favorite: favorite,
            reprompt: reprompt == ((existing.reprompt ?? 0) != 0) ? existing.reprompt : (reprompt ? 1 : 0),
            fields: buildCustomFields(),
            login: existing.cipherType == .login ? buildLoginPayload(existing: existing.login) : existing.login,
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
