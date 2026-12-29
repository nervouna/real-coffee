import Foundation
import RealCoffeeKit

enum LargeTypeField: Equatable, Identifiable {
    case username, keyID, password, credential, totp
    case cardholder, cardNumber, expiration, securityCode
    case ssn, passport, license
    case hidden(index: Int, label: String)

    var id: String {
        switch self {
        case .username: "username"
        case .keyID: "key-id"
        case .password, .credential: "password"
        case .totp: "totp"
        case .cardholder: "cardholder"
        case .cardNumber: "card-number"
        case .expiration: "expiration"
        case .securityCode: "card-code"
        case .ssn: "ssn"
        case .passport: "passport"
        case .license: "license"
        case .hidden(let index, _): "field-\(index)"
        }
    }

    var label: String {
        switch self {
        case .username: "Username"
        case .keyID: "Key ID"
        case .password: "Password"
        case .credential: "Credential"
        case .totp: "TOTP Code"
        case .cardholder: "Cardholder"
        case .cardNumber: "Number"
        case .expiration: "Expiration"
        case .securityCode: "Security Code"
        case .ssn: "SSN"
        case .passport: "Passport Number"
        case .license: "License Number"
        case .hidden(_, let name): name
        }
    }

    fileprivate var offersRowAction: Bool {
        switch self {
        case .password, .credential, .totp, .cardNumber, .securityCode, .hidden: true
        default: false
        }
    }

    fileprivate var isPrimary: Bool {
        self == .password || self == .credential || self == .cardNumber
    }

    @MainActor
    func isAvailable(for item: FfiVaultItem, store: VaultStore) -> Bool {
        self != .totp || (try? store.totpCode(for: item)) != nil
    }
}

struct LargeTypeValue: Equatable {
    let label: String
    let value: String
}

struct LargeTypePresentation: Equatable {
    let orderedFields: [LargeTypeField]
    let selectedIndex: Int

    var current: LargeTypeField {
        orderedFields[selectedIndex]
    }

    #if os(macOS)
    var startsAtPrimary: Bool { current.isPrimary }
    #endif

    @MainActor
    init?(item: FfiVaultItem, startingAt fieldId: String?, store: VaultStore) {
        let candidates = Self.candidates(of: item).filter { $0.isAvailable(for: item, store: store) }
        guard !candidates.isEmpty else { return nil }
        orderedFields = candidates
        if let fieldId {
            guard let requested = candidates.firstIndex(where: { $0.id == fieldId }) else { return nil }
            selectedIndex = requested
        } else {
            selectedIndex = candidates.firstIndex(where: \.isPrimary) ?? 0
        }
    }

    static func orderedField(id: String, of item: FfiVaultItem) -> LargeTypeField? {
        candidates(of: item).first { $0.id == id }
    }

    static func fields(of item: FfiVaultItem) -> [LargeTypeField] {
        candidates(of: item).filter(\.offersRowAction)
    }

    private static func candidates(of item: FfiVaultItem) -> [LargeTypeField] {
        var fields: [LargeTypeField] = []
        switch item.cipherType {
        case .login:
            if nonEmpty(item.login?.username) {
                fields.append(item.isApiCredential ? .keyID : .username)
            }
            if nonEmpty(item.login?.password) {
                fields.append(item.isApiCredential ? .credential : .password)
            }
            if !item.isApiCredential, nonEmpty(item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines)) {
                fields.append(.totp)
            }
        case .card:
            if nonEmpty(item.card?.cardholderName) { fields.append(.cardholder) }
            if nonEmpty(item.card?.number) { fields.append(.cardNumber) }
            if nonEmpty(item.card?.expMonth) || nonEmpty(item.card?.expYear) { fields.append(.expiration) }
            if nonEmpty(item.card?.code) { fields.append(.securityCode) }
        case .identity:
            if nonEmpty(item.identity?.ssn) { fields.append(.ssn) }
            if nonEmpty(item.identity?.passportNumber) { fields.append(.passport) }
            if nonEmpty(item.identity?.licenseNumber) { fields.append(.license) }
        case .secureNote:
            break
        case .sshKey, .other:
            return []
        }

        for (index, field) in ApiCredentialPresentation.detailFields(of: item).enumerated() {
            guard field.fieldType == .hidden, nonEmpty(field.value) else { continue }
            let label = field.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Field"
            fields.append(.hidden(index: index, label: label))
        }
        return fields
    }

    private static func nonEmpty(_ value: String?) -> Bool {
        value?.isEmpty == false
    }
}
