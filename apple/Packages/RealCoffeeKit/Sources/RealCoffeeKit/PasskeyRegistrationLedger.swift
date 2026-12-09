import CryptoKit
import Foundation

public struct PasskeyRegistrationTicket: Sendable, Equatable {
    public let creationDate: String
    let fingerprint: String
    let attachesToExistingItem: Bool
}

public enum PasskeyRegistrationCleanup: Sendable {
    case removed
    case notFound
    case failed(any Error)
}

struct PasskeyRegistrationRecord: Codable, Equatable {
    let fingerprint: String
    let attachesToExistingItem: Bool
    let startedAtUnixSecs: Int64
    var abandoned: Bool
    var credentialKey: String?

    var keys: Set<String> {
        Set([fingerprint, credentialKey].compactMap { $0 })
    }
}

struct PasskeyRegistrationLedger {
    static let defaultsKey = "realcoffee.pendingPasskeyRegistrations"
    static let inFlightLimitSecs: Int64 = 600

    let defaults: UserDefaults?

    var records: [PasskeyRegistrationRecord] {
        guard let data = defaults?.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([PasskeyRegistrationRecord].self, from: data)
        else {
            return []
        }
        return decoded
    }

    func save(_ records: [PasskeyRegistrationRecord]) {
        guard let defaults else {
            return
        }
        if records.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    func insert(_ record: PasskeyRegistrationRecord) {
        save(records.filter { $0.fingerprint != record.fingerprint } + [record])
    }

    func remove(fingerprint: String) {
        save(records.filter { $0.fingerprint != fingerprint })
    }

    func markAbandoned(fingerprint: String, credentialIdRaw: Data?) {
        save(records.map { record in
            var updated = record
            if record.fingerprint == fingerprint {
                updated.abandoned = true
                if let credentialIdRaw {
                    updated.credentialKey = Self.credentialKey(credentialIdRaw)
                }
            }
            return updated
        })
    }

    var hiddenKeys: Set<String> {
        records.reduce(into: Set<String>()) { $0.formUnion($1.keys) }
    }

    func settleable(now: Date) -> [PasskeyRegistrationRecord] {
        let nowSecs = Int64(now.timeIntervalSince1970)
        return records.filter { $0.abandoned || nowSecs - $0.startedAtUnixSecs >= Self.inFlightLimitSecs }
    }

    static func credentialKey(_ credentialIdRaw: Data) -> String {
        "credential:" + SHA256.hash(data: credentialIdRaw).map { String(format: "%02x", $0) }.joined()
    }

    static func keys(of credential: FfiVaultFido2Credential) -> Set<String> {
        var keys = Set<String>()
        if let fingerprint = fingerprint(of: credential) {
            keys.insert(fingerprint)
        }
        if let encodedId = credential.credentialId,
           let raw = AutoFillCredentialMapper.decodePasskeyCredentialId(encodedId) {
            keys.insert(credentialKey(raw))
        }
        return keys
    }

    static func creationDate(for now: Date) -> (date: Date, text: String) {
        let millis = (now.timeIntervalSince1970 * 1000).rounded(.down)
        let date = Date(timeIntervalSince1970: millis / 1000)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (date, formatter.string(from: date))
    }

    static func fingerprint(userHandle: Data, creationDate: Date) -> String {
        let millis = Int64((creationDate.timeIntervalSince1970 * 1000).rounded())
        var hasher = SHA256()
        hasher.update(data: userHandle)
        hasher.update(data: Data("\n\(millis)".utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(of credential: FfiVaultFido2Credential) -> String? {
        guard let encodedHandle = credential.userHandle,
              let userHandle = AutoFillCredentialMapper.decodeBase64Url(encodedHandle),
              let rawDate = credential.creationDate,
              let date = parseDate(rawDate)
        else {
            return nil
        }
        return fingerprint(userHandle: userHandle, creationDate: date)
    }

    static func matches(_ credential: FfiVaultFido2Credential, in fingerprints: Set<String>) -> Bool {
        guard !fingerprints.isEmpty else {
            return false
        }
        return !keys(of: credential).isDisjoint(with: fingerprints)
    }

    static func withoutCredentials(matching fingerprints: Set<String>, in items: [FfiVaultItem]) -> [FfiVaultItem] {
        guard !fingerprints.isEmpty else {
            return items
        }
        return items.map { item in
            guard var login = item.login,
                  login.fido2Credentials.contains(where: { matches($0, in: fingerprints) })
            else {
                return item
            }
            login.fido2Credentials.removeAll { matches($0, in: fingerprints) }
            var filtered = item
            filtered.login = login
            return filtered
        }
    }

    private static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        return ISO8601DateFormatter().date(from: raw)
    }
}
