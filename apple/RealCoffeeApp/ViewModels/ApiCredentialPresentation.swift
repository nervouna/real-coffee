import Foundation
import RealCoffeeKit

struct ApiCredentialRow: Equatable {
    let title: String
    let value: String
    let isSecret: Bool
    let isEndpoint: Bool
    let note: String?
}

enum ApiCredentialPresentation {
    static let markerFieldName = "Real Coffee kind"
    static let expiresFieldName = "Expires"

    static func typeTitle(of item: FfiVaultItem) -> String {
        if item.isApiCredential {
            return "API Credential"
        }
        switch item.cipherType {
        case .login: return "Login"
        case .secureNote: return "Secure Note"
        case .card: return "Card"
        case .identity: return "Identity"
        case .sshKey: return "SSH Key"
        case .other(let code): return "Type \(code)"
        }
    }

    static func systemImage(of item: FfiVaultItem) -> String {
        if item.isApiCredential {
            return "key.horizontal"
        }
        switch item.cipherType {
        case .login: return "person.badge.key.fill"
        case .secureNote: return "note.text"
        case .card: return "creditcard.fill"
        case .identity: return "person.text.rectangle.fill"
        case .sshKey: return "terminal.fill"
        case .other: return "doc.fill"
        }
    }

    static func showsLoginOnlyParts(of item: FfiVaultItem) -> Bool {
        !item.isApiCredential
    }

    static func rows(for item: FfiVaultItem, today: Date = .now) -> [ApiCredentialRow] {
        guard item.isApiCredential, let login = item.login else {
            return []
        }
        var rows: [ApiCredentialRow] = []
        if let password = login.password, !password.isEmpty {
            rows.append(ApiCredentialRow(title: "Credential", value: password, isSecret: true, isEndpoint: false, note: nil))
        }
        if let username = login.username, !username.isEmpty {
            rows.append(ApiCredentialRow(title: "Key ID", value: username, isSecret: false, isEndpoint: false, note: nil))
        }
        for entry in login.uris {
            if let uri = entry.uri, !uri.isEmpty {
                rows.append(ApiCredentialRow(title: "Endpoint", value: uri, isSecret: false, isEndpoint: true, note: nil))
            }
        }
        if let expiry = item.apiCredentialExpiry {
            rows.append(ApiCredentialRow(
                title: "Expires",
                value: expiry,
                isSecret: false,
                isEndpoint: false,
                note: expiringCredentialDueText(expiry: expiry, today: today)
            ))
        }
        return rows
    }

    static func detailFields(of item: FfiVaultItem) -> [FfiVaultField] {
        guard item.isApiCredential else {
            return item.fields
        }
        var hidExpires = item.apiCredentialExpiry == nil
        return item.fields.filter { field in
            if field.name == markerFieldName, field.fieldType == .text {
                return false
            }
            if !hidExpires,
               field.fieldType == .text,
               field.name?.caseInsensitiveCompare(expiresFieldName) == .orderedSame {
                hidExpires = true
                return false
            }
            return true
        }
    }
}
