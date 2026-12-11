import Foundation
import RealCoffeeKit

struct LargeTypeField: Equatable, Identifiable {
    enum Source: Equatable {
        case value(String)
        case totp
    }

    let id: String
    let label: String
    let source: Source
}

struct LargeTypeValue: Equatable {
    let label: String
    let value: String
}

enum LargeTypePresentation {
    static func fields(of item: FfiVaultItem) -> [LargeTypeField] {
        var fields: [LargeTypeField] = []
        switch item.cipherType {
        case .login:
            if let password = nonEmpty(item.login?.password) {
                fields.append(LargeTypeField(
                    id: "password",
                    label: item.isApiCredential ? "Credential" : "Password",
                    source: .value(password)
                ))
            }
            if !item.isApiCredential,
               nonEmpty(item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines)) != nil {
                fields.append(LargeTypeField(id: "totp", label: "TOTP Code", source: .totp))
            }
        case .card:
            if let number = nonEmpty(item.card?.number) {
                fields.append(LargeTypeField(id: "card-number", label: "Number", source: .value(number)))
            }
            if let code = nonEmpty(item.card?.code) {
                fields.append(LargeTypeField(id: "card-code", label: "Security Code", source: .value(code)))
            }
        default:
            break
        }
        for (index, field) in ApiCredentialPresentation.detailFields(of: item).enumerated()
        where field.fieldType == .hidden {
            guard let value = nonEmpty(field.value) else { continue }
            fields.append(LargeTypeField(
                id: "field-\(index)",
                label: nonEmpty(field.name) ?? "Field",
                source: .value(value)
            ))
        }
        return fields
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
