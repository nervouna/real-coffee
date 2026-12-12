import Foundation

public enum NativeMessagingRequestId: Codable, Sendable, Equatable, Hashable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    case string(String)
    case int(Int)

    public init(stringLiteral value: String) {
        self = .string(value)
    }

    public init(integerLiteral value: Int) {
        self = .int(value)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        throw DecodingError.typeMismatch(
            NativeMessagingRequestId.self,
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "Expected string or integer request id."
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        }
    }
}

public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public func decode<T: Decodable>(
        _ type: T.Type,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try decoder.decode(type, from: data)
    }

    public static func fromEncodable<T: Encodable>(
        _ value: T,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> JSONValue {
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

public struct NativeMessagingRequest: Codable, Sendable, Equatable {
    public let id: NativeMessagingRequestId?
    public let method: String
    public let params: JSONValue?
    public let userActivity: Bool?

    public init(
        id: NativeMessagingRequestId? = nil,
        method: String,
        params: JSONValue? = nil,
        userActivity: Bool? = nil
    ) {
        self.id = id
        self.method = method
        self.params = params
        self.userActivity = userActivity
    }

    public var isUserActivity: Bool {
        userActivity == true
    }
}

public enum NativeMessagingMethod: String, CaseIterable, Sendable {
    case ping
    case getStatus
    case unlockWithBiometrics
    case unlockWithPassword
    case lock
    case verifyMasterPassword
    case sync
    case listItemsForUri
    case searchItems
    case getItem
    case getItemWithMasterPassword
    case generateTotp
    case createItem
    case updateItem
    case generatePassword
    case generatePassphrase
    case passkeyList = "passkey_list"
    case passkeyCreate = "passkey_create"
    case passkeyAssert = "passkey_assert"
}

public enum NativeMessagingErrorCode: String, Codable, Sendable, Equatable {
    case notSignedIn
    case locked
    case biometricsCancelled
    case biometricsUnavailable
    case authFailed
    case invalidRequest
    case notFound
    case networkError
    case syncInProgress
    case conflict
    case repromptRequired
    case internalError
}

public struct NativeMessagingErrorPayload: Codable, Sendable, Equatable {
    public let code: NativeMessagingErrorCode
    public let message: String

    public init(code: NativeMessagingErrorCode, message: String) {
        self.code = code
        self.message = message
    }
}

public struct NativeMessagingResponse: Codable, Sendable, Equatable {
    public let id: NativeMessagingRequestId?
    public let ok: Bool
    public let result: JSONValue?
    public let error: NativeMessagingErrorPayload?

    public init(
        id: NativeMessagingRequestId?,
        ok: Bool,
        result: JSONValue? = nil,
        error: NativeMessagingErrorPayload? = nil
    ) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }

    public static func success<T: Encodable>(
        id: NativeMessagingRequestId?,
        result: T
    ) throws -> NativeMessagingResponse {
        let encoded = try JSONValue.fromEncodable(result)
        return NativeMessagingResponse(id: id, ok: true, result: encoded, error: nil)
    }

    public static func failure(
        id: NativeMessagingRequestId?,
        code: NativeMessagingErrorCode,
        message: String
    ) -> NativeMessagingResponse {
        NativeMessagingResponse(
            id: id,
            ok: false,
            result: nil,
            error: NativeMessagingErrorPayload(code: code, message: message)
        )
    }

    public func decodeResult<T: Decodable>(_ type: T.Type) throws -> T {
        guard let result else {
            throw DecodingError.valueNotFound(
                type,
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Response does not contain a result payload."
                )
            )
        }
        return try result.decode(type)
    }
}

public struct NativeVaultStatusResult: Codable, Sendable, Equatable {
    public let status: String
    public let email: String?
    public let baseUrl: String?
    public let canUnlockWithBiometrics: Bool
    public let lastSyncAt: String?
    public let version: String

    public init(
        status: String,
        email: String?,
        baseUrl: String?,
        canUnlockWithBiometrics: Bool,
        lastSyncAt: String?,
        version: String
    ) {
        self.status = status
        self.email = email
        self.baseUrl = baseUrl
        self.canUnlockWithBiometrics = canUnlockWithBiometrics
        self.lastSyncAt = lastSyncAt
        self.version = version
    }
}

public struct NativeSyncResult: Codable, Sendable, Equatable {
    public let ciphers: UInt64
    public let folders: UInt64
    public let collections: UInt64
    public let syncedAtMs: Int64
    public let lastSyncAt: String?

    public init(
        ciphers: UInt64,
        folders: UInt64,
        collections: UInt64,
        syncedAtMs: Int64,
        lastSyncAt: String?
    ) {
        self.ciphers = ciphers
        self.folders = folders
        self.collections = collections
        self.syncedAtMs = syncedAtMs
        self.lastSyncAt = lastSyncAt
    }
}

public struct NativeVaultLoginUriDTO: Codable, Sendable, Equatable {
    public let uri: String?
    public let matchType: UInt8?

    public init(uri: String?, matchType: UInt8? = nil) {
        self.uri = uri
        self.matchType = matchType
    }
}

public struct NativeVaultFieldDTO: Codable, Sendable, Equatable {
    public let name: String?
    public let fieldType: String
    public let value: String?
    public let linkedId: UInt32?

    public init(
        name: String?,
        fieldType: String = "text",
        value: String?,
        linkedId: UInt32? = nil
    ) {
        self.name = name
        self.fieldType = fieldType
        self.value = value
        self.linkedId = linkedId
    }
}

public struct NativeVaultItemSummary: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let cipherType: String
    public let folderId: String?
    public let favorite: Bool
    public let reprompt: UInt8?
    public let username: String?
    public let uris: [NativeVaultLoginUriDTO]
    public let hasTotp: Bool
    public let score: Int64
    public let domainMatched: Bool
    public let matchedFields: [String]
    public let subtitle: String?
    public let isApiCredential: Bool

    private enum CodingKeys: String, CodingKey {
        case id, name, cipherType, folderId, favorite, reprompt, username, uris, hasTotp
        case score, domainMatched, matchedFields, subtitle, isApiCredential
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(cipherType, forKey: .cipherType)
        try container.encodeIfPresent(folderId, forKey: .folderId)
        try container.encode(favorite, forKey: .favorite)
        try container.encodeIfPresent(reprompt, forKey: .reprompt)
        try container.encodeIfPresent(username, forKey: .username)
        try container.encode(uris, forKey: .uris)
        try container.encode(hasTotp, forKey: .hasTotp)
        try container.encode(score, forKey: .score)
        try container.encode(domainMatched, forKey: .domainMatched)
        try container.encode(matchedFields, forKey: .matchedFields)
        try container.encode(subtitle, forKey: .subtitle)
        if isApiCredential {
            try container.encode(true, forKey: .isApiCredential)
        }
    }
}

extension NativeVaultItemSummary {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        cipherType = try container.decode(String.self, forKey: .cipherType)
        folderId = try container.decodeIfPresent(String.self, forKey: .folderId)
        favorite = try container.decode(Bool.self, forKey: .favorite)
        reprompt = try container.decodeIfPresent(UInt8.self, forKey: .reprompt)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        uris = try container.decode([NativeVaultLoginUriDTO].self, forKey: .uris)
        hasTotp = try container.decode(Bool.self, forKey: .hasTotp)
        score = try container.decode(Int64.self, forKey: .score)
        domainMatched = try container.decode(Bool.self, forKey: .domainMatched)
        matchedFields = try container.decode([String].self, forKey: .matchedFields)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        isApiCredential = try container.decodeIfPresent(Bool.self, forKey: .isApiCredential) ?? false
    }
}

public struct NativeRepromptItemSummary: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let cipherType: String
    public let folderId: String?
    public let favorite: Bool
    public let reprompt: UInt8?
    public let username: String?
    public let uris: [NativeVaultLoginUriDTO]
    public let hasTotp: Bool
    public let requiresReprompt: Bool
}

public struct NativeItemListResult: Codable, Sendable, Equatable {
    public let items: [NativeVaultItemSummary]

    public init(items: [NativeVaultItemSummary]) {
        self.items = items
    }
}

public struct NativeTotpResult: Codable, Sendable, Equatable {
    public let code: String
    public let periodSeconds: UInt64
    public let remainingSeconds: UInt64

    public init(code: String, periodSeconds: UInt64, remainingSeconds: UInt64) {
        self.code = code
        self.periodSeconds = periodSeconds
        self.remainingSeconds = remainingSeconds
    }
}

public struct NativeVaultLoginDTO: Codable, Sendable, Equatable {
    public let username: String?
    public let password: String?
    public let totp: String?
    public let uris: [NativeVaultLoginUriDTO]?

    public init(
        username: String? = nil,
        password: String? = nil,
        totp: String? = nil,
        uris: [NativeVaultLoginUriDTO]? = nil
    ) {
        self.username = username
        self.password = password
        self.totp = totp
        self.uris = uris
    }
}

public struct NativeVaultSecureNoteDTO: Codable, Sendable, Equatable {
    public let noteType: UInt8

    public init(noteType: UInt8 = 0) {
        self.noteType = noteType
    }
}

public struct NativeVaultCardDTO: Codable, Sendable, Equatable {
    public let cardholderName: String?
    public let brand: String?
    public let number: String?
    public let expMonth: String?
    public let expYear: String?
    public let code: String?
}

public struct NativeVaultIdentityDTO: Codable, Sendable, Equatable {
    public let title: String?
    public let firstName: String?
    public let middleName: String?
    public let lastName: String?
    public let address1: String?
    public let address2: String?
    public let address3: String?
    public let city: String?
    public let state: String?
    public let postalCode: String?
    public let country: String?
    public let company: String?
    public let email: String?
    public let phone: String?
    public let ssn: String?
    public let username: String?
    public let passportNumber: String?
    public let licenseNumber: String?
}

public struct NativeVaultItemDetail: Codable, Sendable, Equatable {
    public let id: String
    public let organizationId: String?
    public let folderId: String?
    public let cipherType: String
    public let name: String
    public let notes: String?
    public let favorite: Bool
    public let reprompt: UInt8?
    public let fields: [NativeVaultFieldDTO]
    public let login: NativeVaultLoginDTO?
    public let secureNote: NativeVaultSecureNoteDTO?
    public let card: NativeVaultCardDTO?
    public let identity: NativeVaultIdentityDTO?
    public let totpCode: NativeTotpResult?
    public let revisionDate: String?
    public let creationDate: String?
    public let deletedDate: String?
    public let isApiCredential: Bool
    public let apiCredentialExpiry: String?
}

public struct NativePasswordGenerationResult: Codable, Sendable, Equatable {
    public let password: String

    public init(password: String) {
        self.password = password
    }
}

public struct NativePassphraseGenerationResult: Codable, Sendable, Equatable {
    public let passphrase: String

    public init(passphrase: String) {
        self.passphrase = passphrase
    }
}

public struct NativeUnlockPasswordParams: Codable, Sendable, Equatable {
    public let masterPassword: String
}

public struct NativeVerifyMasterPasswordParams: Codable, Sendable, Equatable {
    public let masterPassword: String
}

public struct NativeVerifyMasterPasswordResult: Codable, Sendable, Equatable {
    public let verified: Bool
}

public struct NativeGetItemWithMasterPasswordParams: Codable, Sendable, Equatable {
    public let id: String
    public let masterPassword: String
    public let recordUsage: Bool?
    public let includeDeleted: Bool?
}

public struct NativeListItemsForUriParams: Codable, Sendable, Equatable {
    public let uri: String
    public let matchMode: String?
}

public struct NativeSearchItemsParams: Codable, Sendable, Equatable {
    public let query: String
    public let contextUri: String?
    public let includeDeleted: Bool?
}

public struct NativeGetItemParams: Codable, Sendable, Equatable {
    public let id: String
    public let recordUsage: Bool?
    public let includeDeleted: Bool?
}

public struct NativeGenerateTotpParams: Codable, Sendable, Equatable {
    public let itemId: String?
    public let id: String?
    public let secret: String?
    public let timestampSecs: UInt64?
    public let masterPassword: String?
}

public struct NativeCreateItemParams: Codable, Sendable, Equatable {
    public let name: String
    public let cipherType: String?
    public let folderId: String?
    public let organizationId: String?
    public let notes: String?
    public let favorite: Bool?
    public let reprompt: UInt8?
    public let fields: [NativeVaultFieldDTO]?
    public let login: NativeVaultLoginDTO?
    public let secureNote: NativeVaultSecureNoteDTO?
    public let card: NativeVaultCardDTO?
    public let identity: NativeVaultIdentityDTO?
}

public struct NativeUpdateItemParams: Codable, Sendable, Equatable {
    public let id: String
    public let name: String?
    public let folderId: NativeFieldUpdate<String>
    public let notes: String?
    public let favorite: Bool?
    public let reprompt: UInt8?
    public let fields: [NativeVaultFieldDTO]?
    public let login: NativeVaultLoginDTO?
    public let secureNote: NativeVaultSecureNoteDTO?
    public let card: NativeVaultCardDTO?
    public let identity: NativeVaultIdentityDTO?
    public let masterPassword: String?
}

public struct NativeCharClassRuleDTO: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let minCount: UInt32?
}

public enum NativeCharClassOption: Codable, Sendable, Equatable {
    case bool(Bool)
    case rule(NativeCharClassRuleDTO)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) {
            self = .bool(flag)
            return
        }
        let rule = try container.decode(NativeCharClassRuleDTO.self)
        self = .rule(rule)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let flag):
            try container.encode(flag)
        case .rule(let rule):
            try container.encode(rule)
        }
    }

    public func toFfiRule() -> FfiCharClassRule {
        switch self {
        case .bool(let flag):
            return flag ? .optional : .disabled
        case .rule(let rule):
            return FfiCharClassRule(enabled: rule.enabled, minCount: rule.minCount ?? 0)
        }
    }
}

public struct NativeGeneratePasswordParams: Codable, Sendable, Equatable {
    public let length: UInt32?
    public let uppercase: NativeCharClassOption?
    public let lowercase: NativeCharClassOption?
    public let digits: NativeCharClassOption?
    public let symbols: NativeCharClassOption?
    public let excludeAmbiguous: Bool?
}

public struct NativeGeneratePassphraseParams: Codable, Sendable, Equatable {
    public let wordCount: UInt32?
    public let separator: String?
    public let capitalize: Bool?
    public let includeNumber: Bool?
}

public struct NativePasskeyListParams: Codable, Sendable, Equatable {
    public let rpId: String
    public let allowCredentialIds: [String]?
    public let includeReprompt: Bool?
}

public struct NativePasskeySummary: Codable, Sendable, Equatable {
    public let itemId: String
    public let itemName: String
    public let username: String?
    public let credentialId: String
    public let vaultCredentialId: String?
    public let rpId: String?
    public let rpName: String?
    public let userName: String?
    public let userDisplayName: String?
    public let creationDate: String?
    public let discoverable: Bool
    public let credentialIndex: UInt32
    public let requiresReprompt: Bool

    public init(
        itemId: String,
        itemName: String,
        username: String?,
        credentialId: String,
        vaultCredentialId: String?,
        rpId: String?,
        rpName: String?,
        userName: String?,
        userDisplayName: String?,
        creationDate: String?,
        discoverable: Bool,
        credentialIndex: UInt32,
        requiresReprompt: Bool = false
    ) {
        self.itemId = itemId
        self.itemName = itemName
        self.username = username
        self.credentialId = credentialId
        self.vaultCredentialId = vaultCredentialId
        self.rpId = rpId
        self.rpName = rpName
        self.userName = userName
        self.userDisplayName = userDisplayName
        self.creationDate = creationDate
        self.discoverable = discoverable
        self.credentialIndex = credentialIndex
        self.requiresReprompt = requiresReprompt
    }
}

public struct NativePasskeyListResult: Codable, Sendable, Equatable {
    public let passkeys: [NativePasskeySummary]

    public init(passkeys: [NativePasskeySummary]) {
        self.passkeys = passkeys
    }
}

public struct NativePasskeyCreateParams: Codable, Sendable, Equatable {
    public let rpId: String
    public let rpName: String?
    public let userHandle: String
    public let userName: String?
    public let userDisplayName: String?
    public let challenge: String?
    public let origin: String?
    public let crossOrigin: Bool?
    public let clientDataJson: String?
    public let clientDataHash: String?
    public let pubKeyCredParams: [Int64]?
    public let discoverable: Bool?
    public let requireUserVerification: Bool?
    public let userVerification: String?
    public let creationDate: String?
    public let targetItemId: String?
    public let itemName: String?
    public let excludeCredentialIds: [String]?
    public let biometricReprompt: Bool?
    public let masterPassword: String?
}

public struct NativePasskeyCreateResult: Codable, Sendable, Equatable {
    public let itemId: String
    public let itemName: String
    public let id: String
    public let rawId: String
    public let clientDataJson: String
    public let authenticatorData: String
    public let attestationObject: String
    public let publicKeySpki: String
    public let algorithm: Int64
    public let transports: [String]

    public init(
        itemId: String,
        itemName: String,
        id: String,
        rawId: String,
        clientDataJson: String,
        authenticatorData: String,
        attestationObject: String,
        publicKeySpki: String,
        algorithm: Int64,
        transports: [String]
    ) {
        self.itemId = itemId
        self.itemName = itemName
        self.id = id
        self.rawId = rawId
        self.clientDataJson = clientDataJson
        self.authenticatorData = authenticatorData
        self.attestationObject = attestationObject
        self.publicKeySpki = publicKeySpki
        self.algorithm = algorithm
        self.transports = transports
    }
}

public struct NativePasskeyAssertParams: Codable, Sendable, Equatable {
    public let itemId: String?
    public let credentialId: String?
    public let rpId: String
    public let challenge: String?
    public let origin: String?
    public let crossOrigin: Bool?
    public let clientDataJson: String?
    public let clientDataHash: String?
    public let requireUserVerification: Bool?
    public let userVerification: String?
    public let biometricReprompt: Bool?
    public let masterPassword: String?
}

public struct NativePasskeyAssertResult: Codable, Sendable, Equatable {
    public let itemId: String
    public let itemName: String
    public let id: String
    public let rawId: String
    public let clientDataJson: String
    public let authenticatorData: String
    public let signature: String
    public let userHandle: String?
    public let counterUpdated: Bool

    public init(
        itemId: String,
        itemName: String,
        id: String,
        rawId: String,
        clientDataJson: String,
        authenticatorData: String,
        signature: String,
        userHandle: String?,
        counterUpdated: Bool
    ) {
        self.itemId = itemId
        self.itemName = itemName
        self.id = id
        self.rawId = rawId
        self.clientDataJson = clientDataJson
        self.authenticatorData = authenticatorData
        self.signature = signature
        self.userHandle = userHandle
        self.counterUpdated = counterUpdated
    }
}
