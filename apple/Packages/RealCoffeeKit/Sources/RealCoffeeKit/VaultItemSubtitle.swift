import Foundation

public enum VaultItemSubtitle {
    public static func text(for item: FfiVaultItem) -> String? {
        if case .other = item.cipherType {
            return nil
        }
        let ownValues = kindValues(of: item)
        if (item.reprompt ?? 0) != 0 {
            return first(ownValues)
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
        first(item.fields.filter { $0.fieldType == .text }.map(\.value))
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
