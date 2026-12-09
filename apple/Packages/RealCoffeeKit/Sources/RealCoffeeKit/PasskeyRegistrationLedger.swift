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
    static let legacyDefaultsKey = "realcoffee.pendingPasskeyRegistrations"
    static let recordKeyPrefix = "realcoffee.pendingPasskeyRegistration."
    static let inFlightLimitSecs: Int64 = 600

    let defaults: UserDefaults?

    static func recordKey(fingerprint: String) -> String {
        recordKeyPrefix + fingerprint
    }

    var records: [PasskeyRegistrationRecord] {
        guard let defaults else {
            return []
        }
        if defaults.object(forKey: Self.legacyDefaultsKey) != nil {
            defaults.removeObject(forKey: Self.legacyDefaultsKey)
        }
        return defaults.dictionaryRepresentation()
            .filter { $0.key.hasPrefix(Self.recordKeyPrefix) }
            .compactMap { entry in
                (entry.value as? Data).flatMap { try? JSONDecoder().decode(PasskeyRegistrationRecord.self, from: $0) }
            }
            .sorted { ($0.startedAtUnixSecs, $0.fingerprint) < ($1.startedAtUnixSecs, $1.fingerprint) }
    }

    func record(fingerprint: String) -> PasskeyRegistrationRecord? {
        guard let data = defaults?.data(forKey: Self.recordKey(fingerprint: fingerprint)) else {
            return nil
        }
        return try? JSONDecoder().decode(PasskeyRegistrationRecord.self, from: data)
    }

    func insert(_ record: PasskeyRegistrationRecord) {
        guard let defaults, let data = try? JSONEncoder().encode(record) else {
            return
        }
        defaults.set(data, forKey: Self.recordKey(fingerprint: record.fingerprint))
    }

    func remove(fingerprint: String) {
        defaults?.removeObject(forKey: Self.recordKey(fingerprint: fingerprint))
    }

    func removeAll() {
        guard let defaults else {
            return
        }
        defaults.removeObject(forKey: Self.legacyDefaultsKey)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.recordKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    func markAbandoned(fingerprint: String, credentialIdRaw: Data?) {
        guard var updated = record(fingerprint: fingerprint) else {
            return
        }
        updated.abandoned = true
        if let credentialIdRaw {
            updated.credentialKey = Self.credentialKey(credentialIdRaw)
        }
        insert(updated)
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
