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
