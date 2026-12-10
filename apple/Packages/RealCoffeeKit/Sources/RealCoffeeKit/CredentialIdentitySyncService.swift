import AuthenticationServices
import Foundation
import Security

public struct CredentialIdentityStoreState: Sendable, Equatable {
    public let isEnabled: Bool
    public let supportsIncrementalUpdates: Bool

    public init(isEnabled: Bool, supportsIncrementalUpdates: Bool) {
        self.isEnabled = isEnabled
        self.supportsIncrementalUpdates = supportsIncrementalUpdates
    }
}

public protocol CredentialIdentityStoreClient: Sendable {
    func state() async -> CredentialIdentityStoreState
    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws
    func removeAllCredentialIdentities() async throws
}

public struct SystemCredentialIdentityStore: CredentialIdentityStoreClient {
    public static let autoFillEntitlement = "com.apple.developer.authentication-services.autofill-credential-provider"

    private let requireEntitlement: Bool

    public init(requireEntitlement: Bool = true) {
        self.requireEntitlement = requireEntitlement
    }

    public func state() async -> CredentialIdentityStoreState {
        if shouldBypassLiveStore() {
            return CredentialIdentityStoreState(isEnabled: false, supportsIncrementalUpdates: false)
        }
        let storeState = await ASCredentialIdentityStore.shared.state()
        return CredentialIdentityStoreState(
            isEnabled: storeState.isEnabled,
            supportsIncrementalUpdates: storeState.supportsIncrementalUpdates
        )
    }

    public func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {
        if shouldBypassLiveStore() {
            return
        }
        try await ASCredentialIdentityStore.shared.replaceCredentialIdentities(identities)
    }

    public func removeAllCredentialIdentities() async throws {
        if shouldBypassLiveStore() {
            return
        }
        try await ASCredentialIdentityStore.shared.removeAllCredentialIdentities()
    }

    public static func hasAutoFillEntitlement() -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, autoFillEntitlement as CFString, nil)
        else {
            return false
        }
        return (value as? Bool) == true
        #else
        return false
        #endif
    }

    private func shouldBypassLiveStore() -> Bool {
        guard requireEntitlement else {
            return false
        }
        #if os(macOS)
        return !Self.hasAutoFillEntitlement()
        #elseif os(iOS)
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #else
        return false
        #endif
    }
}

public enum AutoFillCredentialMapper {
    public static func targetUri(from serviceIdentifier: ASCredentialServiceIdentifier) -> String? {
        let raw = serviceIdentifier.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return nil
        }

        switch serviceIdentifier.type {
        case .domain:
            return normalizeWebUrl(raw)
        case .URL:
            return raw.contains("://") ? raw : "https://\(raw)"
        case .app:
            return raw.contains("://") ? raw : "iosapp://\(raw)"
        @unknown default:
            return raw.contains("://") ? raw : "https://\(raw)"
        }
    }

    public static func targetUris(from serviceIdentifiers: [ASCredentialServiceIdentifier]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for identifier in serviceIdentifiers {
            guard let uri = targetUri(from: identifier), seen.insert(uri).inserted else {
                continue
            }
            result.append(uri)
        }
        return result
    }

    public static func serviceIdentifier(for loginUri: FfiVaultLoginUri) -> ASCredentialServiceIdentifier? {
        guard let raw = loginUri.uri?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }

        let mode = loginUri.matchType ?? 0
        guard mode <= 3 else {
            return nil
        }

        if let schemeRange = raw.range(of: "://") {
            let scheme = raw[..<schemeRange.lowerBound].lowercased()
            if scheme == "androidapp" {
                return nil
            }
            if scheme == "iosapp" {
                let host = URLComponents(string: raw)?.host?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    ?? String(raw[schemeRange.upperBound...]).split(separator: "/").first.map(String.init)
                guard let normalized = host?.lowercased(), !normalized.isEmpty else {
                    return nil
                }
                return ASCredentialServiceIdentifier(identifier: normalized, type: .domain)
            }
            guard scheme == "http" || scheme == "https" || scheme == "ws" || scheme == "wss" else {
                return nil
            }
        }

        let normalizedCandidate = normalizeWebUrl(raw)

        guard let components = URLComponents(string: normalizedCandidate),
              let rawHost = components.host?.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased(),
              !rawHost.isEmpty
        else {
            return nil
        }

        if mode == 2 || mode == 3 {
            return ASCredentialServiceIdentifier(identifier: normalizedCandidate, type: .URL)
        }

        if components.port != nil || rawHost.contains(":") || isIPv4Address(rawHost) {
            return ASCredentialServiceIdentifier(identifier: normalizedCandidate, type: .URL)
        }

        if mode == 1 {
            let scheme = components.scheme?.lowercased() ?? "https"
            return ASCredentialServiceIdentifier(identifier: "\(scheme)://\(rawHost)", type: .URL)
        }

        return ASCredentialServiceIdentifier(identifier: rawHost, type: .domain)
    }

    public static func serviceIdentifier(
        _ candidate: ASCredentialServiceIdentifier,
        matches item: FfiVaultItem
    ) -> Bool {
        guard let login = item.login else {
            return false
        }
        return login.uris.contains { loginUri in
            guard let registered = serviceIdentifier(for: loginUri) else {
                return false
            }
            return registered.type == candidate.type && registered.identifier == candidate.identifier
        }
    }

    public static func credentialIdentities(
        from items: [FfiVaultItem],
        frecency: [String: FfiFrecencyEntry] = [:]
    ) -> [ASPasswordCredentialIdentity] {
        var identities: [ASPasswordCredentialIdentity] = []

        for item in items where item.deletedDate == nil && item.cipherType == .login && !item.isApiCredential {
            guard let login = item.login else {
                continue
            }
            let username = login.username ?? ""
            let password = login.password ?? ""
            guard !username.isEmpty || !password.isEmpty else {
                continue
            }

            let rank = computeRank(for: item, frecency: frecency)
            var seenServices = Set<String>()

            for loginUri in login.uris {
                guard let sid = serviceIdentifier(for: loginUri) else {
                    continue
                }
                let dedupKey = "\(sid.type.rawValue):\(sid.identifier)"
                guard seenServices.insert(dedupKey).inserted else {
                    continue
                }
                let identity = ASPasswordCredentialIdentity(
                    serviceIdentifier: sid,
                    user: username,
                    recordIdentifier: item.id
                )
                identity.rank = rank
                identities.append(identity)
            }
        }

        return identities
    }

    public static func passkeyCredentialIdentities(
        from items: [FfiVaultItem],
        frecency: [String: FfiFrecencyEntry] = [:]
    ) -> [ASPasskeyCredentialIdentity] {
        var identities: [ASPasskeyCredentialIdentity] = []

        for item in items where item.deletedDate == nil && item.cipherType == .login && !item.isApiCredential {
            guard let login = item.login else {
                continue
            }
            let rank = computeRank(for: item, frecency: frecency)
            var seenKeys = Set<String>()

            for credential in login.fido2Credentials {
                guard let rawRpId = credential.rpId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawRpId.isEmpty
                else {
                    continue
                }
                let rpId = rawRpId.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                guard !rpId.isEmpty,
                      let rawCredentialId = credential.credentialId,
                      let credentialID = decodePasskeyCredentialId(rawCredentialId),
                      !credentialID.isEmpty
                else {
                    continue
                }

                let dedupKey = "\(rpId):\(encodeBase64Url(credentialID))"
                guard seenKeys.insert(dedupKey).inserted else {
                    continue
                }

                let userName = [
                    credential.userName,
                    credential.userDisplayName,
                    login.username,
                ]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty } ?? ""

                let userHandle = decodePasskeyUserHandle(credential.userHandle)
                let recordIdentifier = passkeyRecordIdentifier(
                    itemId: item.id,
                    credentialIdRaw: credentialID
                )

                let identity = ASPasskeyCredentialIdentity(
                    relyingPartyIdentifier: rpId,
                    userName: userName,
                    credentialID: credentialID,
                    userHandle: userHandle,
                    recordIdentifier: recordIdentifier
                )
                identity.rank = rank
                identities.append(identity)
            }
        }

        return identities
    }

    public static func allCredentialIdentities(
        from items: [FfiVaultItem],
        frecency: [String: FfiFrecencyEntry] = [:]
    ) -> [any ASCredentialIdentity] {
        let passwords: [any ASCredentialIdentity] = credentialIdentities(from: items, frecency: frecency)
        let passkeys: [any ASCredentialIdentity] = passkeyCredentialIdentities(from: items, frecency: frecency)
        var identities = passwords + passkeys
        if #available(macOS 15.0, iOS 18.0, *) {
            identities += oneTimeCodeCredentialIdentities(from: items, frecency: frecency)
        }
        return identities
    }

    @available(macOS 15.0, iOS 18.0, *)
    public static func oneTimeCodeCredentialIdentities(
        from items: [FfiVaultItem],
        frecency: [String: FfiFrecencyEntry] = [:]
    ) -> [ASOneTimeCodeCredentialIdentity] {
        var identities: [ASOneTimeCodeCredentialIdentity] = []

        for item in items where item.deletedDate == nil && item.cipherType == .login && !item.isApiCredential {
            guard let login = item.login,
                  let totp = login.totp,
                  !totp.isEmpty
            else {
                continue
            }

            let username = login.username ?? ""
            let label = username.isEmpty ? item.name : username
            let rank = computeRank(for: item, frecency: frecency)
            var seenServices = Set<String>()

            for loginUri in login.uris {
                guard let sid = serviceIdentifier(for: loginUri) else {
                    continue
                }
                let dedupKey = "\(sid.type.rawValue):\(sid.identifier)"
                guard seenServices.insert(dedupKey).inserted else {
                    continue
                }
                let identity = ASOneTimeCodeCredentialIdentity(
                    serviceIdentifier: sid,
                    label: label,
                    recordIdentifier: item.id
                )
                identity.rank = rank
                identities.append(identity)
            }
        }

        return identities
    }

    public static func passkeyRecordIdentifier(itemId: String, credentialIdRaw: Data) -> String {
        "passkey:\(itemId):\(encodeBase64Url(credentialIdRaw))"
    }

    public static func parsePasskeyRecordIdentifier(
        _ recordIdentifier: String?
    ) -> (itemId: String, credentialIdRaw: Data)? {
        guard let recordIdentifier, recordIdentifier.hasPrefix("passkey:") else {
            return nil
        }
        let remainder = recordIdentifier.dropFirst("passkey:".count)
        guard let separator = remainder.lastIndex(of: ":") else {
            return nil
        }
        let itemId = String(remainder[..<separator])
        let encodedCredentialId = String(remainder[remainder.index(after: separator)...])
        guard !itemId.isEmpty,
              let credentialIdRaw = decodeBase64Url(encodedCredentialId),
              !credentialIdRaw.isEmpty
        else {
            return nil
        }
        return (itemId, credentialIdRaw)
    }

    public static func decodePasskeyCredentialId(_ encoded: String) -> Data? {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("b64.") {
            return decodeBase64Url(String(trimmed.dropFirst(4)))
        }
        if let uuid = UUID(uuidString: trimmed) {
            return withUnsafeBytes(of: uuid.uuid) { Data($0) }
        }
        return decodeBase64Url(trimmed)
    }

    public static func decodePasskeyUserHandle(_ encoded: String?) -> Data {
        guard let raw = encoded?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return Data()
        }
        if let decoded = decodeBase64Url(raw) {
            return decoded
        }
        if let standard = Data(base64Encoded: raw) {
            return standard
        }
        return Data()
    }

    public static func encodeBase64Url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeBase64Url(_ encoded: String) -> Data? {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        let unpadded = trimmed.replacingOccurrences(of: "=", with: "")
        guard !unpadded.isEmpty else {
            return nil
        }
        var base64 = unpadded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }

    private static func computeRank(
        for item: FfiVaultItem,
        frecency: [String: FfiFrecencyEntry]
    ) -> Int {
        let favoriteBonus = item.favorite ? 10_000 : 0
        let useBonus = Int(min(frecency[item.id]?.useCount ?? 0, 1_000))
        return favoriteBonus + useBonus
    }

    private static func normalizeWebUrl(_ raw: String) -> String {
        if raw.contains("://") {
            return raw
        }
        if !raw.hasPrefix("[") && raw.filter({ $0 == ":" }).count >= 2 {
            return "https://[\(raw)]"
        }
        return "https://\(raw)"
    }

    private static func isIPv4Address(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }
}

public actor CredentialIdentitySyncService {
    private let store: any CredentialIdentityStoreClient
    private var lastRequest: Task<Void, Never>?

    public init(store: any CredentialIdentityStoreClient = SystemCredentialIdentityStore()) {
        self.store = store
    }

    public func isEnabled() async -> Bool {
        await store.state().isEnabled
    }

    public func sync(
        items: [FfiVaultItem],
        frecency: [String: FfiFrecencyEntry] = [:]
    ) async throws {
        try await inRequestOrder { store in
            guard await store.state().isEnabled else {
                return
            }
            let identities = AutoFillCredentialMapper.allCredentialIdentities(from: items, frecency: frecency)
            try await store.replaceCredentialIdentities(identities)
        }
    }

    public func sync(
        frecency: [String: FfiFrecencyEntry] = [:],
        loadingItems loadItems: @escaping @Sendable () async throws -> [FfiVaultItem]
    ) async throws {
        try await inRequestOrder { store in
            guard await store.state().isEnabled else {
                return
            }
            let items = try await loadItems()
            let identities = AutoFillCredentialMapper.allCredentialIdentities(from: items, frecency: frecency)
            try await store.replaceCredentialIdentities(identities)
        }
    }

    public func clearAll() async throws {
        try await inRequestOrder { store in
            guard await store.state().isEnabled else {
                return
            }
            try await store.removeAllCredentialIdentities()
        }
    }

    private func inRequestOrder(
        _ operation: @escaping @Sendable (any CredentialIdentityStoreClient) async throws -> Void
    ) async throws {
        let previous = lastRequest
        let store = store
        let request = Task {
            await previous?.value
            try await operation(store)
        }
        lastRequest = Task {
            _ = await request.result
        }
        try await request.value
    }
}
