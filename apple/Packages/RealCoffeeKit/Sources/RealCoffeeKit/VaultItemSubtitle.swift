import Foundation

public enum VaultItemSubtitle {
    private static let markerName = apiCredentialMarkerName()
    private static let markerValue = apiCredentialMarkerValue()
    private static let expiresName = apiCredentialExpiresName().lowercased()

    public static func text(for item: FfiVaultItem) -> String? {
        if case .other = item.cipherType {
            return nil
        }
        let ownValues = kindValues(of: item)
        if (item.reprompt ?? 0) != 0 {
            return first(ownValues)
        }
        if item.cipherType == .secureNote, let notes = item.notes {
            let analysis = analyzeDotenv(source: notes)
            switch analysis.kind {
            case .ordinary:
                break
            case .invalid:
                return nil
            case .complete:
                let count = analysis.occurrences.count
                return count == 1 ? "1 variable" : "\(count) variables"
            }
        }
        return first(ownValues + [firstNotesLine(of: item), firstTextField(of: item)])
    }

    private static func kindValues(of item: FfiVaultItem) -> [String?] {
        switch item.cipherType {
        case .login:
            return [item.login?.username] + (item.login?.uris.map(\.uri) ?? [])
        case .card:
            return [item.card?.cardholderName, item.card?.brand]
        case .identity:
            let fullName = [item.identity?.firstName, item.identity?.lastName]
                .compactMap(clean)
                .joined(separator: " ")
            return [fullName, item.identity?.email]
        case .sshKey:
            return [item.sshKey?.keyFingerprint]
        case .secureNote, .other:
            return []
        }
    }

    private static func firstNotesLine(of item: FfiVaultItem) -> String? {
        first(item.notes?.components(separatedBy: .newlines) ?? [])
    }

    private static func firstTextField(of item: FfiVaultItem) -> String? {
        var skipExpiry = item.isApiCredential && item.apiCredentialExpiry != nil
        for field in item.fields where field.fieldType == .text {
            if item.cipherType == .login, field.name == markerName, field.value == markerValue {
                continue
            }
            if skipExpiry, field.name?.lowercased() == expiresName {
                skipExpiry = false
                continue
            }
            if let value = clean(field.value) {
                return value
            }
        }
        return nil
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func first(_ values: [String?]) -> String? {
        values.lazy.compactMap(clean).first
    }
}
