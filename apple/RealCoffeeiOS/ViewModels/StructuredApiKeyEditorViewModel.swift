import Foundation
import Observation
import RealCoffeeKit

struct StructuredApiKeyDetails: Equatable, Sendable {
    var provider: String
    var env: String
    var apiKey: String
    var baseUrl: String
    var scopes: String
    var expiresAt: String
    var extraFields: [FfiExtractedApiKeyField]

    private static let providerKeys: Set<String> = ["provider", "vendor", "service"]
    private static let envKeys: Set<String> = ["env", "environment", "stage"]
    private static let baseUrlKeys: Set<String> = ["baseurl", "endpoint", "url", "hostname", "host"]
    private static let scopesKeys: Set<String> = ["scopes", "scope", "permissions"]
    private static let expiresAtKeys: Set<String> = ["expiresat", "expires", "expiration", "validuntil"]
    private static let primaryKeyNames: Set<String> = ["apikey", "credential", "key", "token", "secret", "secretkey"]

    static func normalizeKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static func parse(from item: FfiVaultItem, extracted: FfiApiKeyNote?) -> StructuredApiKeyDetails {
        let fields = extracted?.fields ?? []
        var provider = ""
        var env = ""
        var apiKey = ""
        var baseUrl = ""
        var scopes = ""
        var expiresAt = ""
        var primaryIndex: Int?
        var consumedIndices = Set<Int>()

        if let preferredIndex = fields.firstIndex(where: {
            $0.isSecret && primaryKeyNames.contains(normalizeKey($0.name))
        }) {
            primaryIndex = preferredIndex
        } else if let hiddenIndex = fields.firstIndex(where: {
            $0.isSecret && $0.source == .customFieldHidden
        }) {
            primaryIndex = hiddenIndex
        } else if let anySecretIndex = fields.firstIndex(where: \.isSecret) {
            primaryIndex = anySecretIndex
        }

        if let primaryIndex {
            apiKey = fields[primaryIndex].value
            consumedIndices.insert(primaryIndex)
        }

        for (index, field) in fields.enumerated() where !consumedIndices.contains(index) {
            let norm = normalizeKey(field.name)
            if provider.isEmpty && providerKeys.contains(norm) {
                provider = field.value
                consumedIndices.insert(index)
            } else if env.isEmpty && envKeys.contains(norm) {
                env = field.value
                consumedIndices.insert(index)
            } else if baseUrl.isEmpty && baseUrlKeys.contains(norm) {
                baseUrl = field.value
                consumedIndices.insert(index)
            } else if scopes.isEmpty && scopesKeys.contains(norm) {
                scopes = field.value
                consumedIndices.insert(index)
            } else if expiresAt.isEmpty && expiresAtKeys.contains(norm) {
                expiresAt = field.value
                consumedIndices.insert(index)
            } else if norm == "type" && normalizeKey(field.value) == "apicredential" {
                consumedIndices.insert(index)
            }
        }

        let extras = fields.enumerated().compactMap { index, field in
            consumedIndices.contains(index) ? nil : field
        }

        return StructuredApiKeyDetails(
            provider: provider,
            env: env,
            apiKey: apiKey,
            baseUrl: baseUrl,
            scopes: scopes,
            expiresAt: expiresAt,
            extraFields: extras
        )
    }

    static func exportDotEnv(from item: FfiVaultItem, extracted: FfiApiKeyNote?) -> String {
        let details = parse(from: item, extracted: extracted)
        var lines: [String] = []
        var seenKeys = Set<String>()

        func appendEntry(_ key: String, _ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenKeys.insert(key).inserted else {
                return
            }
            lines.append("\(key)=\(formatDotEnvValue(trimmed))")
        }

        appendEntry("PROVIDER", details.provider)
        appendEntry("ENV", details.env)
        appendEntry("API_KEY", details.apiKey)
        appendEntry("BASE_URL", details.baseUrl)
        appendEntry("SCOPES", details.scopes)
        appendEntry("EXPIRES_AT", details.expiresAt)

        for extra in details.extraFields {
            let envKey = toEnvVarName(extra.name)
            if !envKey.isEmpty {
                appendEntry(envKey, extra.value)
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func formatDotEnvValue(_ value: String) -> String {
        let needsQuotes = value.contains(where: {
            $0.isWhitespace || $0 == "#" || $0 == "\"" || $0 == "'" || $0 == "$" || $0 == "=" || $0 == ","
        })
        guard needsQuotes else {
            return value
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    private static func toEnvVarName(_ raw: String) -> String {
        var result = ""
        var prevUnderscore = false
        for scalar in raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                prevUnderscore = false
            } else if !prevUnderscore && !result.isEmpty {
                result.append("_")
                prevUnderscore = true
            }
        }
        while result.hasSuffix("_") {
            result.removeLast()
        }
        return result
    }
}

@MainActor
@Observable
final class StructuredApiKeyEditorViewModel {
    private static let canonicalFieldKeys: Set<String> = [
        "provider", "env", "apikey", "baseurl", "scopes", "expiresat",
    ]

    let existingItem: FfiVaultItem?
    private let existingPrimarySecretFieldName: String?

    var name: String = ""
    var provider: String = ""
    var env: String = ""
    var apiKey: String = ""
    var baseUrl: String = ""
    var scopes: String = ""
    var expiresAt: String = ""
    var extraFields: [EditableApiKeyExtraField] = []
    var notes: String = ""
    var folderId: String?
    var favorite: Bool = false
    var isSaving: Bool = false
    var errorMessage: String?

    var isEditing: Bool {
        existingItem != nil
    }

    var editFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(name)
        hasher.combine(provider)
        hasher.combine(env)
        hasher.combine(apiKey)
        hasher.combine(baseUrl)
        hasher.combine(scopes)
        hasher.combine(expiresAt)
        hasher.combine(notes)
        hasher.combine(folderId)
        hasher.combine(favorite)
        for field in extraFields {
            hasher.combine(field.id)
            hasher.combine(field.name)
            hasher.combine(field.value)
            hasher.combine(field.secret)
        }
        return hasher.finalize()
    }

    init(folderId: String? = nil) {
        self.existingItem = nil
        self.existingPrimarySecretFieldName = nil
        self.folderId = folderId
    }

    init(editing item: FfiVaultItem, extracted: FfiApiKeyNote?) {
        self.existingItem = item
        self.name = item.name
        self.folderId = item.folderId
        self.favorite = item.favorite
        self.notes = item.notes ?? ""

        let parsed = StructuredApiKeyDetails.parse(from: item, extracted: extracted)
        self.provider = parsed.provider
        self.env = parsed.env
        self.apiKey = parsed.apiKey
        self.baseUrl = parsed.baseUrl
        self.scopes = parsed.scopes
        self.expiresAt = parsed.expiresAt

        let primarySecretField = extracted?.fields.first(where: {
            $0.isSecret && $0.source == .customFieldHidden
        }) ?? extracted?.fields.first(where: \.isSecret)
        self.existingPrimarySecretFieldName = primarySecretField?.name

        let primaryNorm = primarySecretField.map { StructuredApiKeyDetails.normalizeKey($0.name) }
        self.extraFields = item.fields.compactMap { field in
            let fieldName = field.name ?? ""
            let norm = StructuredApiKeyDetails.normalizeKey(fieldName)
            if Self.canonicalFieldKeys.contains(norm) || norm == primaryNorm {
                return nil
            }
            if norm == "type" && StructuredApiKeyDetails.normalizeKey(field.value ?? "") == "apicredential" {
                return nil
            }
            if field.fieldType != .text && field.fieldType != .hidden && field.fieldType != .boolean {
                return nil
            }
            return EditableApiKeyExtraField(
                name: fieldName,
                value: field.value ?? "",
                secret: field.fieldType == .hidden
            )
        }
    }

    func addExtraField() {
        extraFields.append(EditableApiKeyExtraField())
    }

    func removeExtraField(id: UUID) {
        extraFields.removeAll { $0.id == id }
    }

    @discardableResult
    func save(store: VaultStore) async -> FfiVaultItem? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "API key name cannot be empty."
            return nil
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            errorMessage = "API key credential cannot be empty."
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
            let spec = buildCreateSpec(trimmedName: trimmedName)
            return try await store.createApiKeyNote(spec)
        } catch {
            errorMessage = AuthViewModel.describeError(error)
            return nil
        }
    }

    private func structuredPairs() -> [(name: String, value: String, secret: Bool)] {
        [
            ("provider", provider.trimmingCharacters(in: .whitespacesAndNewlines), false),
            ("env", env.trimmingCharacters(in: .whitespacesAndNewlines), false),
            ("base_url", baseUrl.trimmingCharacters(in: .whitespacesAndNewlines), false),
            ("scopes", scopes.trimmingCharacters(in: .whitespacesAndNewlines), false),
            ("expires_at", expiresAt.trimmingCharacters(in: .whitespacesAndNewlines), false),
        ].filter { !$0.value.isEmpty }
    }

    private func buildCreateSpec(trimmedName: String) -> NewFfiApiKeyNote {
        var builtExtras = structuredPairs().map {
            NewFfiApiKeyField(name: $0.name, value: $0.value, secret: $0.secret)
        }
        for extra in extraFields {
            let extraName = extra.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !extraName.isEmpty else {
                continue
            }
            builtExtras.append(
                NewFfiApiKeyField(name: extraName, value: extra.value, secret: extra.secret)
            )
        }
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return NewFfiApiKeyNote(
            name: trimmedName,
            credential: apiKey,
            credentialFieldName: "api_key",
            extraFields: builtExtras,
            notes: trimmedNotes.isEmpty ? nil : notes,
            folderId: folderId,
            favorite: favorite
        )
    }

    private func buildUpdatedItem(from existing: FfiVaultItem, trimmedName: String) -> FfiVaultItem {
        let primaryName = existingPrimarySecretFieldName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPrimaryName = (primaryName?.isEmpty == false) ? primaryName! : "api_key"
        let primaryNorm = StructuredApiKeyDetails.normalizeKey(resolvedPrimaryName)

        var preservedFields: [FfiVaultField] = []
        for field in existing.fields {
            let norm = StructuredApiKeyDetails.normalizeKey(field.name ?? "")
            let isPreservedSpecial = field.fieldType != .text && field.fieldType != .hidden && field.fieldType != .boolean
            let isOnePasswordTypeMarker = norm == "type"
                && StructuredApiKeyDetails.normalizeKey(field.value ?? "") == "apicredential"
            if isPreservedSpecial || isOnePasswordTypeMarker {
                preservedFields.append(field)
            }
        }

        var nextFields: [FfiVaultField] = []
        nextFields.append(contentsOf: preservedFields)
        nextFields.append(
            FfiVaultField(
                name: resolvedPrimaryName,
                fieldType: .hidden,
                value: apiKey,
                linkedId: nil
            )
        )

        for pair in structuredPairs() where StructuredApiKeyDetails.normalizeKey(pair.name) != primaryNorm {
            nextFields.append(
                FfiVaultField(
                    name: pair.name,
                    fieldType: pair.secret ? .hidden : .text,
                    value: pair.value,
                    linkedId: nil
                )
            )
        }

        for extra in extraFields {
            let extraName = extra.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !extraName.isEmpty else {
                continue
            }
            nextFields.append(
                FfiVaultField(
                    name: extraName,
                    fieldType: extra.secret ? .hidden : .text,
                    value: extra.value.isEmpty ? nil : extra.value,
                    linkedId: nil
                )
            )
        }

        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return FfiVaultItem(
            id: existing.id,
            organizationId: existing.organizationId,
            folderId: folderId,
            cipherType: existing.cipherType,
            name: trimmedName,
            notes: trimmedNotes.isEmpty ? nil : notes,
            favorite: favorite,
            reprompt: existing.reprompt,
            fields: nextFields,
            login: existing.login,
            secureNote: existing.secureNote ?? FfiVaultSecureNote(noteType: 0),
            card: existing.card,
            identity: existing.identity,
            passwordHistory: existing.passwordHistory,
            collectionIds: existing.collectionIds,
            revisionDate: existing.revisionDate,
            creationDate: existing.creationDate,
            deletedDate: existing.deletedDate
        )
    }
}
