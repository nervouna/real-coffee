import Foundation

public enum VaultItemSubtitle {
    public static func text(for item: FfiVaultItem) -> String? {
        switch item.cipherType {
        case .login:
            return first([item.login?.username] + (item.login?.uris.map(\.uri) ?? []))
        case .card:
            return first([item.card?.cardholderName, item.card?.brand])
        case .identity:
            let fullName = [item.identity?.firstName, item.identity?.lastName]
                .compactMap(clean)
                .joined(separator: " ")
            return first([fullName, item.identity?.email])
        case .secureNote:
            return first(item.notes?.components(separatedBy: .newlines) ?? [])
        case .sshKey, .other:
            return nil
        }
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
