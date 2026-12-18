import Foundation

public enum NativeMessagingErrorRedactor {
    private static let bearerRegex = try! NSRegularExpression(
        pattern: #"(?i)\bBearer\s+[A-Za-z0-9\-._~+/]+=*"#
    )
    private static let keyValueRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(access_token|accessToken|refresh_token|refreshToken|two_factor_token|twoFactorToken|master_password|masterPassword|user_key|userKey|key_value|keyValue|password|totp|secret)\s*([:=])\s*("[^"]*"|'[^']*'|[^\s,;]+)"#
    )
    private static let jsonFieldRegex = try! NSRegularExpression(
        pattern: #"(?i)"(access_token|accessToken|refresh_token|refreshToken|two_factor_token|twoFactorToken|master_password|masterPassword|user_key|userKey|key_value|keyValue|password|totp|secret)"\s*:\s*"[^"]*""#
    )

    public static func redact(_ message: String, extraSecrets: [String] = []) -> String {
        var sanitized = message
        for secret in extraSecrets where !secret.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        sanitized = replaceMatches(
            in: sanitized,
            regex: bearerRegex,
            template: "Bearer [REDACTED]"
        )
        sanitized = replaceMatches(
            in: sanitized,
            regex: jsonFieldRegex,
            template: "\"$1\":\"[REDACTED]\""
        )
        sanitized = replaceMatches(
            in: sanitized,
            regex: keyValueRegex,
            template: "$1$2[REDACTED]"
        )
        return sanitized
    }

    private static func replaceMatches(
        in input: String,
        regex: NSRegularExpression,
        template: String
    ) -> String {
        let range = NSRange(input.startIndex ..< input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }
}

private enum DispatchError: Error {
    case invalidRequest(String)
    case notFound(String)
    case notSignedIn
    case locked
    case repromptRequired
    case biometricsUnavailable
}

private struct MasterPasswordProof {
    private init() {}

    @MainActor
    static func verify(_ masterPassword: String, with store: VaultStore) async throws -> MasterPasswordProof {
        try await store.verifyMasterPassword(masterPassword)
        return MasterPasswordProof()
    }
}

private struct PasskeyRepromptClearance {
    let itemId: String

    private init(itemId: String) {
        self.itemId = itemId
    }

    init(itemId: String, proof _: MasterPasswordProof) {
        self.init(itemId: itemId)
    }

    @MainActor
    static func verify(itemId: String, reason: String, with store: VaultStore) async throws -> PasskeyRepromptClearance {
        guard store.canVerifyWithBiometrics else {
            throw DispatchError.biometricsUnavailable
        }
        do {
            try await store.verifyWithBiometrics(reason: reason)
        } catch FfiError.VaultLocked {
            throw DispatchError.locked
        } catch FfiError.SignedOut {
            throw DispatchError.notSignedIn
        } catch {
            if Task.isCancelled {
                throw DispatchError.locked
            }
            if case BiometricAuthError.unavailable = error {
                throw DispatchError.biometricsUnavailable
            }
            throw DispatchError.repromptRequired
        }
        return PasskeyRepromptClearance(itemId: itemId)
    }
}

private enum ItemPayload: Encodable {
    case detail(NativeVaultItemDetail)
    case redacted(NativeRepromptItemSummary)

    func encode(to encoder: Encoder) throws {
        switch self {
        case .detail(let detail):
            try detail.encode(to: encoder)
        case .redacted(let summary):
            try summary.encode(to: encoder)
        }
    }
}

private enum UserVerificationPolicy {
    case required
    case preferred
    case discouraged
}

@MainActor
public final class NativeMessagingDispatcher {
    public static let unlockReason = "Unlock Real Coffee for the browser extension"
    public static let userVerificationReason = "Verify it is you before Real Coffee signs with a passkey"

    public static func passkeyRepromptReason(rpId: String) -> String {
        "Verify it is you before Real Coffee signs in to \(rpId) with a protected passkey"
    }

    public static func passkeyCreateRepromptReason(rpId: String) -> String {
        "Verify it is you before Real Coffee saves a passkey for \(rpId) to a protected login"
    }

    private let store: VaultStore
    private let unlockFromApp: (@MainActor () async -> Bool)?
    private let decoder = JSONDecoder()

    public init(store: VaultStore, unlockFromApp: (@MainActor () async -> Bool)? = nil) {
        self.store = store
        self.unlockFromApp = unlockFromApp
    }

    public func dispatch(requestData: Data) async -> Data {
        let response: NativeMessagingResponse
        do {
            let request = try decoder.decode(NativeMessagingRequest.self, from: requestData)
            response = await dispatch(request)
        } catch {
            response = Self.invalidPayloadResponse(for: requestData)
        }
        return Self.encode(response)
    }

    public nonisolated static func invalidPayloadResponse(for requestData: Data) -> NativeMessagingResponse {
        .failure(
            id: requestId(in: requestData),
            code: .invalidRequest,
            message: "Invalid native messaging request payload."
        )
    }

    public nonisolated static func encode(_ response: NativeMessagingResponse) -> Data {
        let encoder = JSONEncoder()
        if let encoded = try? encoder.encode(response) {
            return encoded
        }
        let fallback = NativeMessagingResponse.failure(
            id: response.id,
            code: .internalError,
            message: "Failed to encode native messaging response."
        )
        return (try? encoder.encode(fallback)) ?? Data("{\"ok\":false}".utf8)
    }

    public func dispatch(_ request: NativeMessagingRequest) async -> NativeMessagingResponse {
        var extraSecrets: [String] = []
        do {
            guard let method = NativeMessagingMethod(rawValue: request.method) else {
                throw DispatchError.invalidRequest("Unknown method: \(request.method)")
            }
            switch method {
            case .ping, .getStatus:
                return try NativeMessagingResponse.success(id: request.id, result: currentStatusResult())

            case .unlockWithBiometrics:
                if store.status == .signedOut {
                    throw DispatchError.notSignedIn
                }
                if store.status != .unlocked, await unlockFromApp?() != true {
                    try await store.unlockWithBiometrics(reason: Self.unlockReason)
                }
                return try NativeMessagingResponse.success(id: request.id, result: currentStatusResult())

            case .unlockWithPassword:
                let params = try decodeRequiredParams(NativeUnlockPasswordParams.self, from: request.params)
                extraSecrets.append(params.masterPassword)
                guard !params.masterPassword.isEmpty else {
                    throw DispatchError.invalidRequest("Master password is required.")
                }
                try await store.unlockWithPassword(params.masterPassword)
                return try NativeMessagingResponse.success(id: request.id, result: currentStatusResult())

            case .lock:
                try await store.lock()
                return try NativeMessagingResponse.success(id: request.id, result: currentStatusResult())

            case .verifyMasterPassword:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativeVerifyMasterPasswordParams.self, from: request.params)
                extraSecrets.append(params.masterPassword)
                _ = try await verifyMasterPassword(params.masterPassword)
                return try NativeMessagingResponse.success(
                    id: request.id,
                    result: NativeVerifyMasterPasswordResult(verified: true)
                )

            case .sync:
                guard store.status != .signedOut else {
                    throw DispatchError.notSignedIn
                }
                let summary = try await store.sync()
                let result = NativeSyncResult(
                    ciphers: summary.ciphers,
                    folders: summary.folders,
                    collections: summary.collections,
                    syncedAtMs: summary.syncedAtMs,
                    lastSyncAt: formatDate(store.lastSyncAt)
                )
                return try NativeMessagingResponse.success(id: request.id, result: result)

            case .listItemsForUri:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativeListItemsForUriParams.self, from: request.params)
                let uri = params.uri.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !uri.isEmpty else {
                    throw DispatchError.invalidRequest("URI is required.")
                }
                let mode = try parseUriMatchMode(params.matchMode)
                let options = FfiSearchOptions(
                    query: "",
                    contextUri: uri,
                    folders: store.folders,
                    frecency: store.frecency,
                    nowUnixSecs: Int64(Date.now.timeIntervalSince1970),
                    defaultUriMatchMode: mode,
                    includeDeleted: false
                )
                let hits = RealCoffeeCore.searchItemsWithOptions(store.items, options: options)
                    .filter(\.domainMatched)
                let result = NativeItemListResult(items: hits.map(makeItemSummary))
                return try NativeMessagingResponse.success(id: request.id, result: result)

            case .searchItems:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativeSearchItemsParams.self, from: request.params)
                let hits = store.search(
                    query: params.query,
                    contextUri: params.contextUri,
                    includeDeleted: params.includeDeleted ?? false
                )
                let result = NativeItemListResult(items: hits.map(makeItemSummary))
                return try NativeMessagingResponse.success(id: request.id, result: result)

            case .getItem:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativeGetItemParams.self, from: request.params)
                let itemId = params.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !itemId.isEmpty else {
                    throw DispatchError.invalidRequest("Item id is required.")
                }
                let item = try findItem(id: itemId, includeDeleted: params.includeDeleted ?? false)
                if params.recordUsage == true && !Self.requiresReprompt(item) {
                    store.recordUsage(for: item.id)
                }
                return try NativeMessagingResponse.success(id: request.id, result: itemPayload(item, proof: nil))

            case .getItemWithMasterPassword:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativeGetItemWithMasterPasswordParams.self, from: request.params)
                extraSecrets.append(params.masterPassword)
                let itemId = params.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !itemId.isEmpty else {
                    throw DispatchError.invalidRequest("Item id is required.")
                }
                let proof = try await verifyMasterPassword(params.masterPassword)
                let item = try findItem(id: itemId, includeDeleted: params.includeDeleted ?? false)
                if params.recordUsage == true {
                    store.recordUsage(for: item.id)
                }
                return try NativeMessagingResponse.success(id: request.id, result: itemPayload(item, proof: proof))

            case .generateTotp:
                let params = try decodeRequiredParams(NativeGenerateTotpParams.self, from: request.params)
                if let rawSecret = params.secret {
                    extraSecrets.append(rawSecret)
                }
                if let masterPassword = params.masterPassword {
                    extraSecrets.append(masterPassword)
                }
                let totpCode: FfiTotpCode
                if let targetId = params.itemId ?? params.id {
                    let trimmedId = targetId.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedId.isEmpty else {
                        throw DispatchError.invalidRequest("Item id must not be empty.")
                    }
                    try requireUnlocked()
                    let proof = try await verifyMasterPasswordIfSupplied(params.masterPassword)
                    let item = try findItem(id: trimmedId, includeDeleted: false)
                    try requireClearance(for: item, proof: proof)
                    guard let generated = try store.totpCode(for: item, timestampSecs: params.timestampSecs) else {
                        throw DispatchError.notFound("Item does not have TOTP configured.")
                    }
                    totpCode = generated
                } else if let rawSecret = params.secret?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !rawSecret.isEmpty {
                    if let timestamp = params.timestampSecs {
                        totpCode = try RealCoffeeCore.generateTotp(secret: rawSecret, timestampSecs: timestamp)
                    } else {
                        totpCode = try RealCoffeeCore.generateTotpNow(secret: rawSecret)
                    }
                } else {
                    throw DispatchError.invalidRequest("Either itemId or secret is required.")
                }
                let result = NativeTotpResult(
                    code: totpCode.code,
                    periodSeconds: totpCode.periodSeconds,
                    remainingSeconds: totpCode.remainingSeconds
                )
                return try NativeMessagingResponse.success(id: request.id, result: result)

            case .createItem:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativeCreateItemParams.self, from: request.params)
                extraSecrets.append(contentsOf: collectSecrets(from: params))
                let trimmedName = params.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedName.isEmpty else {
                    throw DispatchError.invalidRequest("Item name cannot be empty.")
                }
                let cipherType = try parseCipherType(params.cipherType ?? "login")
                let newItem = try buildNewItem(params: params, trimmedName: trimmedName, cipherType: cipherType)
                let created = try await store.createItem(newItem)
                try requireLiveRequest()
                return try NativeMessagingResponse.success(id: request.id, result: itemPayload(created, proof: nil))

            case .updateItem:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativeUpdateItemParams.self, from: request.params)
                extraSecrets.append(contentsOf: collectSecrets(from: params))
                let itemId = params.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !itemId.isEmpty else {
                    throw DispatchError.invalidRequest("Item id is required.")
                }
                let proof = try await verifyMasterPasswordIfSupplied(params.masterPassword)
                let existing = try findItem(id: itemId, includeDeleted: false)
                try requireClearance(for: existing, proof: proof)
                let updatedInput = try buildUpdatedItem(existing: existing, params: params)
                let updated = try await store.updateItem(updatedInput)
                try requireUnlocked()
                return try NativeMessagingResponse.success(id: request.id, result: itemPayload(updated, proof: proof))

            case .generatePassword:
                let params = try decodeOptionalParams(NativeGeneratePasswordParams.self, from: request.params)
                let options = FfiPasswordOptions(
                    length: params?.length ?? FfiPasswordOptions.standard.length,
                    uppercase: params?.uppercase?.toFfiRule() ?? FfiPasswordOptions.standard.uppercase,
                    lowercase: params?.lowercase?.toFfiRule() ?? FfiPasswordOptions.standard.lowercase,
                    digits: params?.digits?.toFfiRule() ?? FfiPasswordOptions.standard.digits,
                    symbols: params?.symbols?.toFfiRule() ?? FfiPasswordOptions.standard.symbols,
                    excludeAmbiguous: params?.excludeAmbiguous ?? FfiPasswordOptions.standard.excludeAmbiguous
                )
                let password = try RealCoffeeCore.generatePassword(options)
                return try NativeMessagingResponse.success(
                    id: request.id,
                    result: NativePasswordGenerationResult(password: password)
                )

            case .generatePassphrase:
                let params = try decodeOptionalParams(NativeGeneratePassphraseParams.self, from: request.params)
                let options = FfiPassphraseOptions(
                    wordCount: params?.wordCount ?? FfiPassphraseOptions.standard.wordCount,
                    separator: params?.separator ?? FfiPassphraseOptions.standard.separator,
                    capitalize: params?.capitalize ?? FfiPassphraseOptions.standard.capitalize,
                    includeNumber: params?.includeNumber ?? FfiPassphraseOptions.standard.includeNumber
                )
                let passphrase = try RealCoffeeCore.generatePassphrase(options)
                return try NativeMessagingResponse.success(
                    id: request.id,
                    result: NativePassphraseGenerationResult(passphrase: passphrase)
                )

            case .passkeyList:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativePasskeyListParams.self, from: request.params)
                let result = try await handlePasskeyList(params)
                return try NativeMessagingResponse.success(id: request.id, result: result)

            case .passkeyCreate:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativePasskeyCreateParams.self, from: request.params)
                if let masterPassword = params.masterPassword {
                    extraSecrets.append(masterPassword)
                }
                let result = try await handlePasskeyCreate(params)
                return try NativeMessagingResponse.success(id: request.id, result: result)

            case .passkeyAssert:
                try requireUnlocked()
                let params = try decodeRequiredParams(NativePasskeyAssertParams.self, from: request.params)
                if let masterPassword = params.masterPassword {
                    extraSecrets.append(masterPassword)
                }
                let result = try await handlePasskeyAssert(params)
                return try NativeMessagingResponse.success(id: request.id, result: result)
            }
        } catch {
            let mapped = mapError(error, extraSecrets: extraSecrets)
            return NativeMessagingResponse.failure(
                id: request.id,
                code: mapped.code,
                message: mapped.message
            )
        }
    }

    private func currentStatusResult() -> NativeVaultStatusResult {
        NativeVaultStatusResult(
            status: statusString(store.status),
            email: store.email,
            baseUrl: store.baseUrl,
            canUnlockWithBiometrics: store.canUnlockWithBiometrics,
            lastSyncAt: formatDate(store.lastSyncAt),
            version: RealCoffeeCore.coreVersion()
        )
    }

    private func requireLiveRequest() throws {
        if Task.isCancelled {
            throw DispatchError.locked
        }
    }

    private func requireUnlocked() throws {
        try requireLiveRequest()
        switch store.status {
        case .signedOut:
            throw DispatchError.notSignedIn
        case .locked:
            throw DispatchError.locked
        case .unlocked:
            return
        }
    }

    private func verifyMasterPassword(_ masterPassword: String) async throws -> MasterPasswordProof {
        guard !masterPassword.isEmpty else {
            throw DispatchError.invalidRequest("Master password is required.")
        }
        let proof = try await MasterPasswordProof.verify(masterPassword, with: store)
        try requireUnlocked()
        return proof
    }

    private func verifyMasterPasswordIfSupplied(_ masterPassword: String?) async throws -> MasterPasswordProof? {
        guard let masterPassword else {
            return nil
        }
        return try await verifyMasterPassword(masterPassword)
    }

    private nonisolated static func requiresReprompt(_ item: FfiVaultItem) -> Bool {
        (item.reprompt ?? 0) != 0
    }

    private func requireClearance(for item: FfiVaultItem, proof: MasterPasswordProof?) throws {
        if Self.requiresReprompt(item) && proof == nil {
            throw DispatchError.repromptRequired
        }
    }

    private func itemPayload(_ item: FfiVaultItem, proof: MasterPasswordProof?) -> ItemPayload {
        guard proof != nil || !Self.requiresReprompt(item) else {
            return .redacted(makeRepromptSummary(item))
        }
        return .detail(makeItemDetail(item))
    }

    private func requirePasskeyClearance(for item: FfiVaultItem, clearance: PasskeyRepromptClearance?) throws {
        if Self.requiresReprompt(item) && clearance?.itemId != item.id {
            throw DispatchError.repromptRequired
        }
    }

    private nonisolated static func allowsReprompt(biometricReprompt: Bool?, masterPassword: String?) -> Bool {
        biometricReprompt == true || masterPassword != nil
    }

    private func clearReprompt(
        itemId: String,
        biometricReprompt: Bool?,
        masterPassword: String?,
        reason: String
    ) async throws -> PasskeyRepromptClearance {
        if let masterPassword {
            let proof = try await verifyMasterPassword(masterPassword)
            return PasskeyRepromptClearance(itemId: itemId, proof: proof)
        }
        guard biometricReprompt == true else {
            throw DispatchError.repromptRequired
        }
        return try await PasskeyRepromptClearance.verify(itemId: itemId, reason: reason, with: store)
    }

    private func passkeyItem(id: String, allowReprompt: Bool) throws -> FfiVaultItem {
        let item = try findItem(id: id, includeDeleted: false)
        if !allowReprompt {
            try requirePasskeyClearance(for: item, clearance: nil)
        }
        return item
    }

    private func resolvePasskeyItem(
        itemId: String?,
        credentialId: Data?,
        rpId: String,
        allowReprompt: Bool
    ) async throws -> FfiVaultItem {
        if let itemId {
            return try passkeyItem(id: itemId, allowReprompt: allowReprompt)
        }
        guard let credentialId else {
            throw DispatchError.invalidRequest("Item id or credential id is required.")
        }
        let entries = try await store.listPasskeys(rpId: rpId, allowCredentialIds: [credentialId])
        try requireUnlocked()
        let itemIds = Set(entries.map(\.itemId))
        guard itemIds.count == 1, let resolved = itemIds.first else {
            throw itemIds.isEmpty
                ? DispatchError.notFound("Matching passkey not found.")
                : DispatchError.invalidRequest("Item id is required when several items hold the credential.")
        }
        return try passkeyItem(id: resolved, allowReprompt: allowReprompt)
    }

    private func findItem(id: String, includeDeleted: Bool) throws -> FfiVaultItem {
        if let active = store.items.first(where: { $0.id == id }) {
            return active
        }
        if includeDeleted, let deleted = store.deletedItems.first(where: { $0.id == id }) {
            return deleted
        }
        throw DispatchError.notFound("Vault item not found.")
    }

    private func handlePasskeyList(_ params: NativePasskeyListParams) async throws -> NativePasskeyListResult {
        let rpId = params.rpId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rpId.isEmpty else {
            throw DispatchError.invalidRequest("RP ID is required.")
        }
        let allowIds = try (params.allowCredentialIds ?? []).map {
            try decodeCredentialId($0, field: "allowCredentialIds")
        }
        let entries = try await store.listPasskeys(rpId: rpId, allowCredentialIds: allowIds)
        try requireUnlocked()
        let includeReprompt = params.includeReprompt == true
        let repromptByItem = Dictionary(
            store.items.map { ($0.id, Self.requiresReprompt($0)) },
            uniquingKeysWith: { first, _ in first }
        )
        let disclosed = entries.compactMap { entry -> (FfiVaultPasskeyEntry, Bool)? in
            guard let requiresReprompt = repromptByItem[entry.itemId], includeReprompt || !requiresReprompt else {
                return nil
            }
            return (entry, requiresReprompt)
        }
        let summaries = disclosed.map { entry, requiresReprompt in
            NativePasskeySummary(
                itemId: entry.itemId,
                itemName: entry.itemName,
                username: entry.username,
                credentialId: entry.credentialIdB64,
                vaultCredentialId: entry.credential.credentialId,
                rpId: entry.credential.rpId,
                rpName: entry.credential.rpName,
                userName: entry.credential.userName,
                userDisplayName: entry.credential.userDisplayName,
                creationDate: entry.credential.creationDate,
                discoverable: entry.credential.discoverable?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "false",
                credentialIndex: entry.credentialIndex,
                requiresReprompt: requiresReprompt
            )
        }
        return NativePasskeyListResult(passkeys: summaries)
    }

    private func handlePasskeyCreate(_ params: NativePasskeyCreateParams) async throws -> NativePasskeyCreateResult {
        let rpId = params.rpId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rpId.isEmpty else {
            throw DispatchError.invalidRequest("RP ID is required.")
        }
        let userHandleData = try decodeBase64Url(params.userHandle, field: "userHandle")
        let clientData = try parseClientDataInput(
            challenge: params.challenge,
            origin: params.origin,
            crossOrigin: params.crossOrigin ?? false,
            clientDataJson: params.clientDataJson,
            clientDataHash: params.clientDataHash
        )
        let excludeIds = try (params.excludeCredentialIds ?? []).map {
            try decodeCredentialId($0, field: "excludeCredentialIds")
        }
        let targetItemId = params.targetItemId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTargetId = (targetItemId?.isEmpty == false) ? targetItemId : nil
        let policy = try userVerificationPolicy(
            required: params.requireUserVerification,
            preference: params.userVerification
        )
        let targetItem = try normalizedTargetId.map {
            try passkeyItem(
                id: $0,
                allowReprompt: Self.allowsReprompt(
                    biometricReprompt: params.biometricReprompt,
                    masterPassword: params.masterPassword
                )
            )
        }
        let clearance: PasskeyRepromptClearance?
        let userVerified: Bool
        if let targetItem, Self.requiresReprompt(targetItem) {
            clearance = try await clearReprompt(
                itemId: targetItem.id,
                biometricReprompt: params.biometricReprompt,
                masterPassword: params.masterPassword,
                reason: Self.passkeyCreateRepromptReason(rpId: rpId)
            )
            userVerified = true
        } else {
            clearance = nil
            userVerified = try await verifyUser(policy)
        }
        let ffiRequest = FfiCreatePasskeyRequest(
            rpId: rpId,
            rpName: params.rpName,
            userHandle: userHandleData,
            userName: params.userName ?? "",
            userDisplayName: params.userDisplayName,
            clientData: clientData,
            pubKeyCredParams: params.pubKeyCredParams ?? [],
            discoverable: params.discoverable ?? true,
            userVerified: userVerified,
            creationDate: params.creationDate,
            targetItemId: normalizedTargetId,
            itemName: params.itemName,
            excludeCredentialIds: excludeIds
        )
        try requireUnlocked()
        if let normalizedTargetId {
            try requirePasskeyClearance(for: findItem(id: normalizedTargetId, includeDeleted: false), clearance: clearance)
        }
        let outcome = try await store.createPasskey(ffiRequest)
        try requirePasskeyClearance(for: outcome.item, clearance: clearance)
        let algorithmCode: Int64 = switch outcome.response.algorithm {
        case .es256: -7
        case .edDsa: -8
        }
        return NativePasskeyCreateResult(
            itemId: outcome.item.id,
            itemName: outcome.item.name,
            id: outcome.response.credentialIdB64,
            rawId: outcome.response.credentialIdB64,
            clientDataJson: encodeBase64Url(outcome.response.clientDataJson),
            authenticatorData: encodeBase64Url(outcome.response.authenticatorData),
            attestationObject: encodeBase64Url(outcome.response.attestationObject),
            publicKeySpki: encodeBase64Url(outcome.response.publicKeySpki),
            algorithm: algorithmCode,
            transports: outcome.response.transports
        )
    }

    private func handlePasskeyAssert(_ params: NativePasskeyAssertParams) async throws -> NativePasskeyAssertResult {
        let rpId = params.rpId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rpId.isEmpty else {
            throw DispatchError.invalidRequest("RP ID is required.")
        }
        let clientData = try parseClientDataInput(
            challenge: params.challenge,
            origin: params.origin,
            crossOrigin: params.crossOrigin ?? false,
            clientDataJson: params.clientDataJson,
            clientDataHash: params.clientDataHash
        )
        let itemId: String?
        if let rawItemId = params.itemId {
            let trimmed = rawItemId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DispatchError.invalidRequest("Item id cannot be empty.")
            }
            itemId = trimmed
        } else {
            itemId = nil
        }
        let credentialId: Data? = if let rawCredId = params.credentialId {
            try decodeCredentialId(rawCredId, field: "credentialId")
        } else {
            nil
        }
        let policy = try userVerificationPolicy(
            required: params.requireUserVerification,
            preference: params.userVerification
        )
        let resolvedItem = try await resolvePasskeyItem(
            itemId: itemId,
            credentialId: credentialId,
            rpId: rpId,
            allowReprompt: Self.allowsReprompt(
                biometricReprompt: params.biometricReprompt,
                masterPassword: params.masterPassword
            )
        )
        let resolvedItemId = resolvedItem.id
        let clearance: PasskeyRepromptClearance?
        let userVerified: Bool
        if Self.requiresReprompt(resolvedItem) {
            clearance = try await clearReprompt(
                itemId: resolvedItemId,
                biometricReprompt: params.biometricReprompt,
                masterPassword: params.masterPassword,
                reason: Self.passkeyRepromptReason(rpId: rpId)
            )
            userVerified = true
        } else {
            clearance = nil
            userVerified = try await verifyUser(policy)
        }
        let ffiRequest = FfiAssertPasskeyRequest(
            itemId: resolvedItemId,
            credentialId: credentialId,
            rpId: rpId,
            clientData: clientData,
            userVerified: userVerified
        )
        try requireUnlocked()
        try requirePasskeyClearance(for: findItem(id: resolvedItemId, includeDeleted: false), clearance: clearance)
        let outcome = try await store.assertPasskey(ffiRequest)
        try requireLiveRequest()
        try requirePasskeyClearance(for: outcome.item, clearance: clearance)
        store.recordUsage(for: outcome.item.id)
        return NativePasskeyAssertResult(
            itemId: outcome.item.id,
            itemName: outcome.item.name,
            id: outcome.response.credentialIdB64,
            rawId: outcome.response.credentialIdB64,
            clientDataJson: encodeBase64Url(outcome.response.clientDataJson),
            authenticatorData: encodeBase64Url(outcome.response.authenticatorData),
            signature: encodeBase64Url(outcome.response.signature),
            userHandle: outcome.response.userHandle.map(encodeBase64Url),
            counterUpdated: outcome.response.counterUpdated
        )
    }

    private func userVerificationPolicy(required: Bool?, preference: String?) throws -> UserVerificationPolicy {
        if required == true {
            return .required
        }
        guard let preference else {
            return .discouraged
        }
        switch preference {
        case "required": return .required
        case "preferred": return .preferred
        case "discouraged": return .discouraged
        default:
            throw DispatchError.invalidRequest("Unsupported userVerification value.")
        }
    }

    private func verifyUser(_ policy: UserVerificationPolicy) async throws -> Bool {
        switch policy {
        case .discouraged:
            return false
        case .required:
            try await authenticateUser()
            return true
        case .preferred:
            guard store.biometricAuthenticator.isBiometricAvailable(
                allowDevicePasscodeFallback: store.allowDevicePasscodeFallback
            ) else {
                return false
            }
            do {
                try await authenticateUser()
            } catch BiometricAuthError.unavailable {
                return false
            }
            return true
        }
    }

    private func authenticateUser() async throws {
        try await store.biometricAuthenticator.authenticate(
            reason: Self.userVerificationReason,
            allowDevicePasscodeFallback: store.allowDevicePasscodeFallback
        )
    }

    private func parseClientDataInput(
        challenge: String?,
        origin: String?,
        crossOrigin: Bool,
        clientDataJson: String?,
        clientDataHash: String?
    ) throws -> FfiPasskeyClientDataInput {
        guard clientDataJson == nil, clientDataHash == nil else {
            throw DispatchError.invalidRequest("clientDataJson and clientDataHash are not accepted.")
        }
        guard let normalizedOrigin = origin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalizedOrigin.isEmpty else {
            throw DispatchError.invalidRequest("origin is required.")
        }
        guard let challengeB64 = challenge else {
            throw DispatchError.invalidRequest("challenge is required.")
        }
        let challengeData = try decodeBase64Url(challengeB64, field: "challenge")
        return .challenge(challenge: challengeData, origin: normalizedOrigin, crossOrigin: crossOrigin)
    }

    private func decodeBase64Url(_ encoded: String, field: String) throws -> Data {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        let unpadded = trimmed.replacingOccurrences(of: "=", with: "")
        guard !unpadded.isEmpty else {
            throw DispatchError.invalidRequest("\(field) cannot be empty.")
        }
        var base64 = unpadded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 {
            throw DispatchError.invalidRequest("Invalid base64url encoding in \(field).")
        }
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let data = Data(base64Encoded: base64) else {
            throw DispatchError.invalidRequest("Invalid base64url encoding in \(field).")
        }
        return data
    }

    private func decodeCredentialId(_ encoded: String, field: String) throws -> Data {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DispatchError.invalidRequest("\(field) cannot be empty.")
        }
        if trimmed.hasPrefix("b64.") {
            return try decodeBase64Url(String(trimmed.dropFirst(4)), field: field)
        }
        if let uuid = UUID(uuidString: trimmed) {
            return withUnsafeBytes(of: uuid.uuid) { Data($0) }
        }
        return try decodeBase64Url(trimmed, field: field)
    }

    private func encodeBase64Url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func decodeOptionalParams<T: Decodable>(_ type: T.Type, from params: JSONValue?) throws -> T? {
        guard let params, params != .null else {
            return nil
        }
        do {
            return try params.decode(type, decoder: decoder)
        } catch {
            throw DispatchError.invalidRequest("Invalid parameters for request.")
        }
    }

    private func decodeRequiredParams<T: Decodable>(_ type: T.Type, from params: JSONValue?) throws -> T {
        guard let params, params != .null else {
            throw DispatchError.invalidRequest("Missing required request parameters.")
        }
        do {
            return try params.decode(type, decoder: decoder)
        } catch {
            throw DispatchError.invalidRequest("Invalid parameters for request.")
        }
    }

    private func summaryUris(_ item: FfiVaultItem) -> [NativeVaultLoginUriDTO] {
        item.login?.uris.map { NativeVaultLoginUriDTO(uri: $0.uri, matchType: $0.matchType) } ?? []
    }

    private func summaryHasTotp(_ item: FfiVaultItem) -> Bool {
        !(item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private func summaryUsername(_ item: FfiVaultItem) -> String? {
        item.login?.username ?? item.identity?.username ?? item.identity?.email
    }

    private func makeItemSummary(_ hit: FfiSearchHit) -> NativeVaultItemSummary {
        let item = hit.item
        return NativeVaultItemSummary(
            id: item.id,
            name: item.name,
            cipherType: cipherTypeString(item.cipherType),
            folderId: item.folderId,
            favorite: item.favorite,
            reprompt: item.reprompt,
            username: summaryUsername(item),
            uris: summaryUris(item),
            hasTotp: summaryHasTotp(item),
            score: hit.score,
            domainMatched: hit.domainMatched,
            matchedFields: hit.matchedFields.map(matchedFieldString),
            subtitle: VaultItemSubtitle.text(for: item),
            isApiCredential: item.isApiCredential
        )
    }

    private func makeRepromptSummary(_ item: FfiVaultItem) -> NativeRepromptItemSummary {
        NativeRepromptItemSummary(
            id: item.id,
            name: item.name,
            cipherType: cipherTypeString(item.cipherType),
            folderId: item.folderId,
            favorite: item.favorite,
            reprompt: item.reprompt,
            username: summaryUsername(item),
            uris: summaryUris(item),
            hasTotp: summaryHasTotp(item),
            requiresReprompt: true
        )
    }

    private func makeItemDetail(_ item: FfiVaultItem) -> NativeVaultItemDetail {
        let totpCode: NativeTotpResult?
        if let generated = try? store.totpCode(for: item) {
            totpCode = NativeTotpResult(
                code: generated.code,
                periodSeconds: generated.periodSeconds,
                remainingSeconds: generated.remainingSeconds
            )
        } else {
            totpCode = nil
        }

        let loginDTO = item.login.map { login in
            NativeVaultLoginDTO(
                username: login.username,
                password: login.password,
                totp: login.totp,
                uris: login.uris.map { NativeVaultLoginUriDTO(uri: $0.uri, matchType: $0.matchType) }
            )
        }

        let cardDTO = item.card.map { card in
            NativeVaultCardDTO(
                cardholderName: card.cardholderName,
                brand: card.brand,
                number: card.number,
                expMonth: card.expMonth,
                expYear: card.expYear,
                code: card.code
            )
        }

        let identityDTO = item.identity.map { identity in
            NativeVaultIdentityDTO(
                title: identity.title,
                firstName: identity.firstName,
                middleName: identity.middleName,
                lastName: identity.lastName,
                address1: identity.address1,
                address2: identity.address2,
                address3: identity.address3,
                city: identity.city,
                state: identity.state,
                postalCode: identity.postalCode,
                country: identity.country,
                company: identity.company,
                email: identity.email,
                phone: identity.phone,
                ssn: identity.ssn,
                username: identity.username,
                passportNumber: identity.passportNumber,
                licenseNumber: identity.licenseNumber
            )
        }

        let fields = item.fields.map {
            NativeVaultFieldDTO(
                name: $0.name,
                fieldType: fieldTypeString($0.fieldType),
                value: $0.value,
                linkedId: $0.linkedId
            )
        }

        return NativeVaultItemDetail(
            id: item.id,
            organizationId: item.organizationId,
            folderId: item.folderId,
            cipherType: cipherTypeString(item.cipherType),
            name: item.name,
            notes: item.notes,
            favorite: item.favorite,
            reprompt: item.reprompt,
            fields: fields,
            login: loginDTO,
            secureNote: item.secureNote.map { NativeVaultSecureNoteDTO(noteType: $0.noteType) },
            card: cardDTO,
            identity: identityDTO,
            totpCode: totpCode,
            revisionDate: item.revisionDate,
            creationDate: item.creationDate,
            deletedDate: item.deletedDate,
            isApiCredential: item.isApiCredential,
            apiCredentialExpiry: item.apiCredentialExpiry
        )
    }

    private func buildNewItem(
        params: NativeCreateItemParams,
        trimmedName: String,
        cipherType: FfiCipherType
    ) throws -> NewFfiVaultItem {
        let fields = try (params.fields ?? []).map(toFfiField)
        let login = params.login.map { dto in
            FfiVaultLogin(
                username: dto.username,
                password: dto.password,
                totp: dto.totp,
                uris: (dto.uris ?? []).map { FfiVaultLoginUri(uri: $0.uri, matchType: $0.matchType) },
                passwordRevisionDate: nil,
                fido2Credentials: []
            )
        }
        let secureNote: FfiVaultSecureNote? = if let sn = params.secureNote {
            FfiVaultSecureNote(noteType: sn.noteType)
        } else if cipherType == .secureNote {
            FfiVaultSecureNote(noteType: 0)
        } else {
            nil
        }
        return NewFfiVaultItem(
            organizationId: params.organizationId,
            folderId: params.folderId,
            cipherType: cipherType,
            name: trimmedName,
            notes: params.notes,
            favorite: params.favorite ?? false,
            reprompt: params.reprompt,
            fields: fields,
            login: login,
            secureNote: secureNote,
            card: params.card.map(toFfiCard),
            identity: params.identity.map(toFfiIdentity)
        )
    }

    private func buildUpdatedItem(
        existing: FfiVaultItem,
        params: NativeUpdateItemParams
    ) throws -> FfiVaultItem {
        let resolvedName: String
        if let providedName = params.name {
            let trimmed = providedName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DispatchError.invalidRequest("Item name cannot be empty.")
            }
            resolvedName = trimmed
        } else {
            resolvedName = existing.name
        }

        let resolvedFields: [FfiVaultField]
        if let providedFields = params.fields {
            resolvedFields = try providedFields.map(toFfiField)
        } else {
            resolvedFields = existing.fields
        }

        let resolvedLogin: FfiVaultLogin?
        if let dto = params.login {
            let uris = dto.uris?.map { FfiVaultLoginUri(uri: $0.uri, matchType: $0.matchType) }
                ?? existing.login?.uris
                ?? []
            resolvedLogin = FfiVaultLogin(
                username: dto.username ?? existing.login?.username,
                password: dto.password ?? existing.login?.password,
                totp: dto.totp ?? existing.login?.totp,
                uris: uris,
                passwordRevisionDate: existing.login?.passwordRevisionDate,
                fido2Credentials: existing.login?.fido2Credentials ?? []
            )
        } else {
            resolvedLogin = existing.login
        }

        return FfiVaultItem(
            id: existing.id,
            organizationId: existing.organizationId,
            folderId: params.folderId.applied(to: existing.folderId),
            cipherType: existing.cipherType,
            name: resolvedName,
            notes: params.notes ?? existing.notes,
            favorite: params.favorite ?? existing.favorite,
            reprompt: params.reprompt ?? existing.reprompt,
            fields: resolvedFields,
            login: resolvedLogin,
            secureNote: params.secureNote.map { FfiVaultSecureNote(noteType: $0.noteType) } ?? existing.secureNote,
            card: params.card.map(toFfiCard) ?? existing.card,
            identity: params.identity.map(toFfiIdentity) ?? existing.identity,
            sshKey: existing.sshKey,
            passwordHistory: existing.passwordHistory,
            collectionIds: existing.collectionIds,
            revisionDate: existing.revisionDate,
            creationDate: existing.creationDate,
            deletedDate: existing.deletedDate
        )
    }

    private func toFfiField(_ dto: NativeVaultFieldDTO) throws -> FfiVaultField {
        FfiVaultField(
            name: dto.name,
            fieldType: try parseFieldType(dto.fieldType),
            value: dto.value,
            linkedId: dto.linkedId
        )
    }

    private func toFfiCard(_ dto: NativeVaultCardDTO) -> FfiVaultCard {
        FfiVaultCard(
            cardholderName: dto.cardholderName,
            brand: dto.brand,
            number: dto.number,
            expMonth: dto.expMonth,
            expYear: dto.expYear,
            code: dto.code
        )
    }

    private func toFfiIdentity(_ dto: NativeVaultIdentityDTO) -> FfiVaultIdentity {
        FfiVaultIdentity(
            title: dto.title,
            firstName: dto.firstName,
            middleName: dto.middleName,
            lastName: dto.lastName,
            address1: dto.address1,
            address2: dto.address2,
            address3: dto.address3,
            city: dto.city,
            state: dto.state,
            postalCode: dto.postalCode,
            country: dto.country,
            company: dto.company,
            email: dto.email,
            phone: dto.phone,
            ssn: dto.ssn,
            username: dto.username,
            passportNumber: dto.passportNumber,
            licenseNumber: dto.licenseNumber
        )
    }

    private func statusString(_ status: VaultStatus) -> String {
        switch status {
        case .signedOut: return "signedOut"
        case .locked: return "locked"
        case .unlocked: return "unlocked"
        }
    }

    private func formatDate(_ date: Date?) -> String? {
        guard let date else {
            return nil
        }
        return date.ISO8601Format()
    }

    private func cipherTypeString(_ type: FfiCipherType) -> String {
        switch type {
        case .login: return "login"
        case .secureNote: return "secureNote"
        case .card: return "card"
        case .identity: return "identity"
        case .sshKey: return "sshKey"
        case .other(let code): return "other:\(code)"
        }
    }

    private func parseCipherType(_ raw: String) throws -> FfiCipherType {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "login": return .login
        case "securenote", "secure_note": return .secureNote
        case "card": return .card
        case "identity": return .identity
        case "sshkey", "ssh_key": return .sshKey
        case let value where value.hasPrefix("other:"):
            let suffix = value.dropFirst("other:".count)
            guard let code = UInt8(suffix) else {
                throw DispatchError.invalidRequest("Unsupported cipherType: \(raw)")
            }
            return .other(code: code)
        default:
            throw DispatchError.invalidRequest("Unsupported cipherType: \(raw)")
        }
    }

    private func fieldTypeString(_ type: FfiFieldType) -> String {
        switch type {
        case .text: return "text"
        case .hidden: return "hidden"
        case .boolean: return "boolean"
        case .linked: return "linked"
        case .other(let code): return "other:\(code)"
        }
    }

    private func parseFieldType(_ raw: String) throws -> FfiFieldType {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "text": return .text
        case "hidden": return .hidden
        case "boolean": return .boolean
        case "linked": return .linked
        case let value where value.hasPrefix("other:"):
            let suffix = value.dropFirst("other:".count)
            guard let code = UInt8(suffix) else {
                throw DispatchError.invalidRequest("Unsupported fieldType: \(raw)")
            }
            return .other(code: code)
        default:
            throw DispatchError.invalidRequest("Unsupported fieldType: \(raw)")
        }
    }

    private func matchedFieldString(_ field: FfiMatchedField) -> String {
        switch field {
        case .domainContext: return "domainContext"
        case .name: return "name"
        case .username: return "username"
        case .uriHost: return "uriHost"
        case .folder: return "folder"
        case .customField: return "customField"
        case .notes: return "notes"
        }
    }

    private func parseUriMatchMode(_ raw: String?) throws -> FfiUriMatchMode {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .baseDomain
        }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "basedomain", "base_domain": return .baseDomain
        case "host": return .host
        case "startswith", "starts_with": return .startsWith
        case "exact": return .exact
        case "regularexpression", "regular_expression", "regex": return .regularExpression
        case "never": return .never
        default:
            throw DispatchError.invalidRequest("Unsupported matchMode: \(raw)")
        }
    }

    private func collectSecrets(from params: NativeCreateItemParams) -> [String] {
        var secrets: [String] = []
        if let pwd = params.login?.password { secrets.append(pwd) }
        if let totp = params.login?.totp { secrets.append(totp) }
        if let notes = params.notes { secrets.append(notes) }
        if let num = params.card?.number { secrets.append(num) }
        if let code = params.card?.code { secrets.append(code) }
        if let ssn = params.identity?.ssn { secrets.append(ssn) }
        for field in params.fields ?? [] where field.fieldType.lowercased() == "hidden" {
            if let value = field.value { secrets.append(value) }
        }
        return secrets
    }

    private func collectSecrets(from params: NativeUpdateItemParams) -> [String] {
        var secrets: [String] = []
        if let masterPassword = params.masterPassword { secrets.append(masterPassword) }
        if let pwd = params.login?.password { secrets.append(pwd) }
        if let totp = params.login?.totp { secrets.append(totp) }
        if let notes = params.notes { secrets.append(notes) }
        if let num = params.card?.number { secrets.append(num) }
        if let code = params.card?.code { secrets.append(code) }
        if let ssn = params.identity?.ssn { secrets.append(ssn) }
        for field in params.fields ?? [] where field.fieldType.lowercased() == "hidden" {
            if let value = field.value { secrets.append(value) }
        }
        return secrets
    }

    private func mapError(
        _ error: Error,
        extraSecrets: [String]
    ) -> (code: NativeMessagingErrorCode, message: String) {
        let pair: (NativeMessagingErrorCode, String)
        if let dispatchError = error as? DispatchError {
            switch dispatchError {
            case .invalidRequest(let message):
                pair = (.invalidRequest, message)
            case .notFound(let message):
                pair = (.notFound, message)
            case .notSignedIn:
                pair = (.notSignedIn, "Account is signed out.")
            case .locked:
                pair = (.locked, "Vault is locked.")
            case .repromptRequired:
                pair = (.repromptRequired, "This item requires the master password.")
            case .biometricsUnavailable:
                pair = (.biometricsUnavailable, "Touch ID cannot verify this request on this Mac.")
            }
        } else if let storeError = error as? VaultStoreError {
            switch storeError {
            case .notSignedIn:
                pair = (.notSignedIn, "Account is signed out.")
            case .biometricsDisabled:
                pair = (.biometricsUnavailable, "Biometric unlock is disabled.")
            case .missingBiometricKey:
                pair = (.biometricsUnavailable, "No biometric key is stored on this Mac.")
            case .syncAlreadyInProgress:
                pair = (.syncInProgress, "Vault sync is already in progress.")
            }
        } else if let bioError = error as? BiometricAuthError {
            switch bioError {
            case .cancelled, .userFallback:
                pair = (.biometricsCancelled, "Touch ID authentication was cancelled.")
            case .unavailable(let message):
                pair = (.biometricsUnavailable, message)
            case .failed:
                pair = (.locked, "Biometric authentication failed; vault remains locked.")
            }
        } else if let ffiError = error as? FfiError {
            switch ffiError {
            case .SignedOut:
                pair = (.notSignedIn, "Account is signed out.")
            case .VaultLocked:
                pair = (.locked, "Vault is locked.")
            case .InvalidInput(let message):
                pair = (.invalidRequest, message)
            case .NotFound(let message):
                pair = (.notFound, message)
            case .Auth(let message):
                pair = (.authFailed, message)
            case .Network(let message):
                pair = (.networkError, message)
            case .Api(let status, let message):
                pair = (.networkError, "Server error (\(status)): \(message)")
            case .Conflict(let message):
                pair = (.conflict, message)
            case .Crypto(let message), .Storage(let message), .Serialization(let message):
                pair = (.internalError, message)
            }
        } else {
            pair = (.internalError, "Internal error.")
        }

        let redactedMessage = NativeMessagingErrorRedactor.redact(pair.1, extraSecrets: extraSecrets)
        return (pair.0, redactedMessage)
    }

    public nonisolated static func requestId(in data: Data) -> NativeMessagingRequestId? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawId = obj["id"]
        else {
            return nil
        }
        if let stringId = rawId as? String {
            return .string(stringId)
        }
        if let numberId = rawId as? NSNumber, CFGetTypeID(numberId) != CFBooleanGetTypeID() {
            return .int(numberId.intValue)
        }
        return nil
    }
}
