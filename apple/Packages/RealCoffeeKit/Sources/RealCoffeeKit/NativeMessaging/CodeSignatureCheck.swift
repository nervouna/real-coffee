#if os(macOS)
import Foundation
import Security

enum CodeSignatureCheck {
    static func guest(attributes: [CFString: Any]) -> SecCode? {
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess else {
            return nil
        }
        return guest
    }

    static func satisfies(_ code: SecCode, requirement: String?) -> Bool {
        guard let requirement else {
            return SecCodeCheckValidity(code, [], nil) == errSecSuccess
        }
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess,
              let compiled
        else {
            return false
        }
        return SecCodeCheckValidity(code, [], compiled) == errSecSuccess
    }
}
#endif
