import Foundation

public enum VaultItemSubtitle {
    private static let markerName = apiCredentialMarkerName()
    private static let markerValue = apiCredentialMarkerValue()
    private static let expiresName = apiCredentialExpiresName().lowercased()

    enum NoteSummary: Equatable {
        case ordinary
        case invalid
        case environment(Int?)

        init(_ item: FfiVaultItem) {
            guard item.cipherType == .secureNote, let source = item.notes else {
                self = .ordinary
                return
            }
            let analysis = analyzeDotenv(source: source)
            switch analysis.kind {
            case .ordinary: self = .ordinary
            case .invalid: self = .invalid
            case .complete:
                let count = analysis.occurrences.count
                guard count > 0 else {
                    self = .invalid
                    return
                }
                self = .environment((item.reprompt ?? 0) == 0 ? count : nil)
            }
        }
    }

    public static func text(for item: FfiVaultItem) -> String? {
        text(for: item, summary: nil)
    }

    static func text(for item: FfiVaultItem, summary: NoteSummary?) -> String? {
        if case .other = item.cipherType {
            return nil
        }
        let ownValues = kindValues(of: item)
        if (item.reprompt ?? 0) != 0 {
            return first(ownValues)
        }
        switch summary ?? NoteSummary(item) {
        case .ordinary:
            break
        case .invalid, .environment(nil):
            return nil
        case .environment(let count?):
            return count == 1 ? "1 variable" : "\(count) variables"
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
