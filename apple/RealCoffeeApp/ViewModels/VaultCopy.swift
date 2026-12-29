import AppKit
import RealCoffeeKit

enum VaultCopyShortcut: CaseIterable, Hashable, Sendable {
    case primary, secondary, tertiary

    var modifiers: NSEvent.ModifierFlags {
        switch self {
        case .primary: .command
        case .secondary: [.command, .shift]
        case .tertiary: [.command, .option]
        }
    }

    var keys: String {
        switch self {
        case .primary: "⌘C"
        case .secondary: "⇧⌘C"
        case .tertiary: "⌥⌘C"
        }
    }
}

enum VaultCopyField: String, Hashable, Sendable {
    case password = "Password"
    case username = "Username"
    case totp = "TOTP"
    case credential = "Credential"
    case keyID = "Key ID"
    case cardNumber = "Card Number"
    case cardholder = "Cardholder"
    case securityCode = "Security Code"
    case email = "Email"
    case name = "Name"
    case note = "Note"
    case title = "Title"
    case publicKey = "Public Key"
    case fingerprint = "Fingerprint"

    var label: String { rawValue }
    var command: String { "Copy \(label)" }
    var hint: String { "\(command) (\(shortcut.keys))" }

    var shortcut: VaultCopyShortcut {
        switch self {
        case .password, .credential, .cardNumber, .email, .note, .publicKey: .primary
        case .username, .keyID, .cardholder, .name, .title, .fingerprint: .secondary
        case .totp, .securityCode: .tertiary
        }
    }

    private static func mapping(for item: FfiVaultItem) -> [Self] {
        switch item.cipherType {
        case .login:
            return item.isApiCredential ? [.credential, .keyID] : [.password, .username, .totp]
        case .card:
            return [.cardNumber, .cardholder, .securityCode]
        case .identity:
            return [.email, .name]
        case .secureNote:
            return [.note, .title]
        case .sshKey:
            return [.publicKey, .fingerprint]
        case .other:
            return []
        }
    }

    static func quickAccessFields(for item: FfiVaultItem) -> [Self] {
        let pendingReprompt = (item.reprompt ?? 0) != 0
        if item.cipherType == .secureNote, pendingReprompt {
            return mapping(for: item).filter { $0 != .title || !item.name.isEmpty }
        }
        return fields(for: item, pendingReprompt: pendingReprompt)
    }

    static func fields(for item: FfiVaultItem, pendingReprompt: Bool = false) -> [Self] {
        mapping(for: item).filter { field in
            if field == .totp {
                return offersTotp(for: item, pendingReprompt: pendingReprompt)
            }
            return field.text(in: item)?.isEmpty == false
        }
    }

    static func offersTotp(for item: FfiVaultItem, pendingReprompt: Bool) -> Bool {
        guard item.cipherType == .login, !item.isApiCredential,
              let secret = item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines),
              !secret.isEmpty else { return false }
        if pendingReprompt { return true }
        return (try? RealCoffeeCore.generateTotpNow(secret: secret)) != nil
    }

    private func text(in item: FfiVaultItem) -> String? {
        switch self {
        case .password, .credential:
            return item.login?.password
        case .username, .keyID:
            return item.login?.username
        case .totp:
            return nil
        case .cardNumber:
            return item.card?.number
        case .cardholder:
            return item.card?.cardholderName
        case .securityCode:
            return item.card?.code
        case .email:
            return item.identity?.email
        case .name:
            guard let identity = item.identity else { return nil }
            return [identity.firstName, identity.middleName, identity.lastName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        case .note:
            guard let text = item.notes, analyzeDotenv(source: text).kind == .ordinary else { return nil }
            return text
        case .title:
            return item.name
        case .publicKey:
            return item.sshKey?.publicKey
        case .fingerprint:
            return item.sshKey?.keyFingerprint
        }
    }

    @MainActor
    func value(in item: FfiVaultItem, store: VaultStore, timestampSecs: UInt64? = nil) -> String? {
        guard Self.mapping(for: item).contains(self) else { return nil }
        if self == .totp {
            return try? store.totpCode(for: item, timestampSecs: timestampSecs)?.code
        }
        guard let value = text(in: item), !value.isEmpty else { return nil }
        return value
    }
}

@MainActor
enum VaultCopyFocus {
    static func allows(_ responder: NSResponder?, quickSearch: Bool = false) -> Bool {
        if let text = responder as? NSTextView {
            guard !text.hasMarkedText(),
                  text.selectedRanges.allSatisfy({ $0.rangeValue.length == 0 })
            else { return false }
            if text.isFieldEditor {
                return quickSearch && !((text as NSText).delegate is NSSecureTextField)
            }
            return !text.isEditable
        }
        if responder is NSText || responder is NSTextField { return false }
        if let client = responder as? any NSTextInputClient {
            return !client.hasMarkedText() && client.selectedRange().location == NSNotFound
        }
        return true
    }
}
