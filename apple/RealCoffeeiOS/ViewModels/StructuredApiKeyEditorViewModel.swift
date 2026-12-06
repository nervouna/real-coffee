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

    enum Slot: Hashable, Sendable {
        case apiKey
        case provider
        case env
        case baseUrl
        case scopes
        case expiresAt
    }

    struct Selection: Equatable, Sendable {
        var indices: [Slot: Int] = [:]
        var typeMarkers: Set<Int> = []

        var consumed: Set<Int> {
            typeMarkers.union(indices.values)
        }
    }

    func value(for slot: Slot) -> String {
        switch slot {
        case .apiKey: return apiKey
        case .provider: return provider
        case .env: return env
        case .baseUrl: return baseUrl
        case .scopes: return scopes
        case .expiresAt: return expiresAt
        }
    }

    private static func metadataSlot(forNormalizedKey norm: String) -> Slot? {
        if providerKeys.contains(norm) { return .provider }
        if envKeys.contains(norm) { return .env }
        if baseUrlKeys.contains(norm) { return .baseUrl }
        if scopesKeys.contains(norm) { return .scopes }
        if expiresAtKeys.contains(norm) { return .expiresAt }
        return nil
    }

    static func select(from fields: [FfiExtractedApiKeyField]) -> Selection {
        var selection = Selection()
        let primaryIndex = fields.firstIndex(where: {
            $0.isSecret && primaryKeyNames.contains(normalizeKey($0.name))
        }) ?? fields.firstIndex(where: {
            $0.isSecret && $0.source == .customFieldHidden
        }) ?? fields.firstIndex(where: \.isSecret)
        selection.indices[.apiKey] = primaryIndex

        for (index, field) in fields.enumerated() where index != primaryIndex {
            let norm = normalizeKey(field.name)
            if let slot = metadataSlot(forNormalizedKey: norm), selection.indices[slot] == nil {
                selection.indices[slot] = index
            } else if norm == "type" && normalizeKey(field.value) == "apicredential" {
                selection.typeMarkers.insert(index)
            }
        }
        return selection
    }

    static func parse(from item: FfiVaultItem, extracted: FfiApiKeyNote?) -> StructuredApiKeyDetails {
        let fields = extracted?.fields ?? []
        let selection = select(from: fields)
        let consumed = selection.consumed

        func selectedValue(_ slot: Slot) -> String {
            selection.indices[slot].map { fields[$0].value } ?? ""
        }

        return StructuredApiKeyDetails(
            provider: selectedValue(.provider),
            env: selectedValue(.env),
            apiKey: selectedValue(.apiKey),
            baseUrl: selectedValue(.baseUrl),
            scopes: selectedValue(.scopes),
            expiresAt: selectedValue(.expiresAt),
            extraFields: fields.enumerated().compactMap { index, field in
                consumed.contains(index) ? nil : field
            }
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
    private struct EditBaseline {
        let details: StructuredApiKeyDetails
        let slotFieldIndices: [StructuredApiKeyDetails.Slot: Int]
        let addedPrimaryFieldName: String
        let extraFieldIndices: [UUID: Int]
        let initialExtras: [UUID: EditableApiKeyExtraField]
    }

    private struct SlotMaterialization {
        let slot: StructuredApiKeyDetails.Slot
        let label: String
        let displayed: String
        let rankedCandidates: [FfiVaultField]
    }

    private static let fallbackPrimaryFieldName = "api_key"

    private static let addedMetadataFieldNames: [(slot: StructuredApiKeyDetails.Slot, name: String)] = [
        (.provider, "provider"),
        (.env, "env"),
        (.baseUrl, "base_url"),
        (.scopes, "scopes"),
        (.expiresAt, "expires_at"),
    ]

    let existingItem: FfiVaultItem?
    private let baseline: EditBaseline?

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

    private var editedDetails: StructuredApiKeyDetails {
        StructuredApiKeyDetails(
            provider: provider,
            env: env,
            apiKey: apiKey,
            baseUrl: baseUrl,
            scopes: scopes,
            expiresAt: expiresAt,
            extraFields: []
        )
    }

    init(folderId: String? = nil) {
        self.existingItem = nil
        self.baseline = nil
        self.folderId = folderId
    }

    init(editing item: FfiVaultItem, extracted: FfiApiKeyNote?) {
        self.existingItem = item
        self.name = item.name
        self.folderId = item.folderId
        self.favorite = item.favorite
        self.notes = item.notes ?? ""

        let candidates = extracted?.fields ?? []
        let selection = StructuredApiKeyDetails.select(from: candidates)
        let parsed = StructuredApiKeyDetails.parse(from: item, extracted: extracted)
        self.provider = parsed.provider
        self.env = parsed.env
        self.apiKey = parsed.apiKey
        self.baseUrl = parsed.baseUrl
        self.scopes = parsed.scopes
        self.expiresAt = parsed.expiresAt

        let candidateFieldIndices = Self.itemFieldIndices(for: candidates, in: item.fields)
        let slotFieldIndices = selection.indices.compactMapValues { candidateFieldIndices[$0] }
        let slotIndices = Set(slotFieldIndices.values)

        var extras: [EditableApiKeyExtraField] = []
        var extraFieldIndices: [UUID: Int] = [:]
        for (index, field) in item.fields.enumerated()
        where !slotIndices.contains(index) && Self.isEditableExtra(field) {
            let extra = EditableApiKeyExtraField(
                name: field.name ?? "",
                value: field.value ?? "",
                secret: field.fieldType == .hidden
            )
            extras.append(extra)
            extraFieldIndices[extra.id] = index
        }
        self.extraFields = extras

        self.baseline = EditBaseline(
            details: parsed,
            slotFieldIndices: slotFieldIndices,
            addedPrimaryFieldName: selection.indices[.apiKey].map { candidates[$0].name } ?? Self.fallbackPrimaryFieldName,
            extraFieldIndices: extraFieldIndices,
            initialExtras: Dictionary(extras.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        )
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

        var pendingUpdate: FfiVaultItem?
        if let existingItem, let baseline {
            let built = buildUpdatedItem(from: existingItem, baseline: baseline, trimmedName: trimmedName)
            if let lost = firstSlotNotYielded(by: built, baseline: baseline) {
                errorMessage = "Another field or a notes line overrides \(lost). Rename that field or edit the notes, then save again."
                return nil
            }
            pendingUpdate = built
        }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            if let pendingUpdate {
                return try await store.updateItem(pendingUpdate)
            }
            let spec = buildCreateSpec(trimmedName: trimmedName)
            return try await store.createApiKeyNote(spec)
        } catch {
            errorMessage = AuthViewModel.describeError(error)
            return nil
        }
    }

    private static func itemFieldIndices(
        for candidates: [FfiExtractedApiKeyField],
        in fields: [FfiVaultField]
    ) -> [Int?] {
        var searchStart = fields.startIndex
        return candidates.map { candidate in
            guard candidate.source != .notesPattern,
                  let index = fields[searchStart...].firstIndex(where: { isSource(of: candidate, $0) })
            else {
                return nil
            }
            searchStart = index + 1
            return index
        }
    }

    private static func isSource(of candidate: FfiExtractedApiKeyField, _ field: FfiVaultField) -> Bool {
        let trimmedName = (field.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmedName.isEmpty ? "field" : trimmedName) == candidate.name else {
            return false
        }
        switch (candidate.source, field.fieldType) {
        case (.customFieldHidden, .hidden), (.customFieldHidden, .other):
            return field.value == candidate.value
        case (.customFieldText, .text):
            return field.value?.trimmingCharacters(in: .whitespacesAndNewlines) == candidate.value
        default:
            return false
        }
    }

    private static func isEditableExtra(_ field: FfiVaultField) -> Bool {
        switch field.fieldType {
        case .text, .hidden, .boolean:
            let isOnePasswordTypeMarker = StructuredApiKeyDetails.normalizeKey(field.name ?? "") == "type"
                && StructuredApiKeyDetails.normalizeKey(field.value ?? "") == "apicredential"
            return !isOnePasswordTypeMarker
        case .linked, .other:
            return false
        }
    }

    private func structuredPairs() -> [(name: String, value: String)] {
        let edited = editedDetails
        return Self.addedMetadataFieldNames.map { entry in
            (name: entry.name, value: edited.value(for: entry.slot).trimmingCharacters(in: .whitespacesAndNewlines))
        }.filter { !$0.value.isEmpty }
    }

    private func buildCreateSpec(trimmedName: String) -> NewFfiApiKeyNote {
        var builtExtras = structuredPairs().map {
            NewFfiApiKeyField(name: $0.name, value: $0.value, secret: false)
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
            credentialFieldName: Self.fallbackPrimaryFieldName,
            extraFields: builtExtras,
            notes: trimmedNotes.isEmpty ? nil : notes,
            folderId: folderId,
            favorite: favorite
        )
    }

    private func slotField(
        _ field: FfiVaultField,
        slot: StructuredApiKeyDetails.Slot,
        baseline: EditBaseline
    ) -> FfiVaultField? {
        let edited = editedDetails.value(for: slot)
        guard edited != baseline.details.value(for: slot) else {
            return field
        }
        let replacement = slot == .apiKey ? edited : edited.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty else {
            return nil
        }
        return FfiVaultField(
            name: field.name,
            fieldType: field.fieldType,
            value: replacement,
            linkedId: field.linkedId
        )
    }

    private func extraField(
        _ field: FfiVaultField,
        editedAs extra: EditableApiKeyExtraField,
        baseline: EditBaseline
    ) -> FfiVaultField {
        guard let initial = baseline.initialExtras[extra.id], extra != initial else {
            return field
        }
        let resolvedName: String?
        if extra.name == initial.name {
            resolvedName = field.name
        } else {
            let trimmed = extra.name.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedName = trimmed.isEmpty ? nil : trimmed
        }
        let resolvedType: FfiFieldType
        if extra.secret == initial.secret {
            resolvedType = field.fieldType
        } else {
            resolvedType = extra.secret ? .hidden : .text
        }
        let resolvedValue = extra.value == initial.value ? field.value : (extra.value.isEmpty ? nil : extra.value)
        return FfiVaultField(
            name: resolvedName,
            fieldType: resolvedType,
            value: resolvedValue,
            linkedId: field.linkedId
        )
    }

    private func buildUpdatedItem(
        from existing: FfiVaultItem,
        baseline: EditBaseline,
        trimmedName: String
    ) -> FfiVaultItem {
        let slotsByFieldIndex = Dictionary(
            baseline.slotFieldIndices.map { ($0.value, $0.key) },
            uniquingKeysWith: { first, _ in first }
        )
        let extraFieldIndices = Set(baseline.extraFieldIndices.values)
        let editedExtrasByFieldIndex = Dictionary(
            extraFields.compactMap { extra in baseline.extraFieldIndices[extra.id].map { ($0, extra) } },
            uniquingKeysWith: { first, _ in first }
        )

        var nextFields: [FfiVaultField] = []
        for (index, field) in existing.fields.enumerated() {
            if let slot = slotsByFieldIndex[index] {
                if let kept = slotField(field, slot: slot, baseline: baseline) {
                    nextFields.append(kept)
                }
            } else if extraFieldIndices.contains(index) {
                if let extra = editedExtrasByFieldIndex[index] {
                    nextFields.append(extraField(field, editedAs: extra, baseline: baseline))
                }
            } else {
                nextFields.append(field)
            }
        }

        let addedExtras: [FfiVaultField] = extraFields.compactMap { extra in
            let extraName = extra.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard baseline.extraFieldIndices[extra.id] == nil, !extraName.isEmpty else {
                return nil
            }
            return FfiVaultField(
                name: extraName,
                fieldType: extra.secret ? .hidden : .text,
                value: extra.value.isEmpty ? nil : extra.value,
                linkedId: nil
            )
        }

        var fields = nextFields + addedExtras
        var lastInsertionIndex = nextFields.count
        for plan in slotMaterializations(baseline: baseline) {
            func yieldsDisplayedValue(_ candidateFields: [FfiVaultField]) -> Bool {
                let candidate = updatedItem(from: existing, trimmedName: trimmedName, fields: candidateFields)
                return Self.parsedValue(of: candidate, for: plan.slot) == plan.displayed
            }
            guard !yieldsDisplayedValue(fields) else {
                continue
            }
            let placements = stride(from: lastInsertionIndex, through: 0, by: -1).flatMap { index in
                plan.rankedCandidates.map { (index: index, field: $0) }
            }
            let winning = placements.first { placement in
                var trial = fields
                trial.insert(placement.field, at: placement.index)
                return yieldsDisplayedValue(trial)
            }
            if let winning {
                fields.insert(winning.field, at: winning.index)
                lastInsertionIndex += 1
            }
        }

        return updatedItem(from: existing, trimmedName: trimmedName, fields: fields)
    }

    private func slotMaterializations(baseline: EditBaseline) -> [SlotMaterialization] {
        let key = apiKey
        let primaryNames = [baseline.addedPrimaryFieldName, Self.fallbackPrimaryFieldName]
        let primary = SlotMaterialization(
            slot: .apiKey,
            label: Self.fallbackPrimaryFieldName,
            displayed: key.trimmingCharacters(in: .whitespacesAndNewlines),
            rankedCandidates: primaryNames.map { FfiVaultField(name: $0, fieldType: .hidden, value: key, linkedId: nil) }
        )
        let edited = editedDetails
        let metadata = Self.addedMetadataFieldNames.map { entry in
            let trimmed = edited.value(for: entry.slot).trimmingCharacters(in: .whitespacesAndNewlines)
            return SlotMaterialization(
                slot: entry.slot,
                label: entry.name,
                displayed: trimmed,
                rankedCandidates: [FfiVaultField(name: entry.name, fieldType: .text, value: trimmed, linkedId: nil)]
            )
        }
        return ([primary] + metadata).filter { !$0.displayed.isEmpty }
    }

    private func firstSlotNotYielded(by item: FfiVaultItem, baseline: EditBaseline) -> String? {
        let parsed = StructuredApiKeyDetails.parse(from: item, extracted: RealCoffeeCore.extractApiKeyNote(item))
        return slotMaterializations(baseline: baseline).first { plan in
            parsed.value(for: plan.slot).trimmingCharacters(in: .whitespacesAndNewlines) != plan.displayed
        }?.label
    }

    private static func parsedValue(of item: FfiVaultItem, for slot: StructuredApiKeyDetails.Slot) -> String {
        StructuredApiKeyDetails.parse(from: item, extracted: RealCoffeeCore.extractApiKeyNote(item))
            .value(for: slot)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updatedItem(
        from existing: FfiVaultItem,
        trimmedName: String,
        fields: [FfiVaultField]
    ) -> FfiVaultItem {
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
            fields: fields,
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
