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
    func replaceCredentialIdentities(_ identities: [ASPasswordCredentialIdentity]) async throws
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

    public func replaceCredentialIdentities(_ identities: [ASPasswordCredentialIdentity]) async throws {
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

    public static func credentialIdentities(
        from items: [FfiVaultItem],
        frecency: [String: FfiFrecencyEntry] = [:]
    ) -> [ASPasswordCredentialIdentity] {
        var identities: [ASPasswordCredentialIdentity] = []

        for item in items where item.deletedDate == nil && item.cipherType == .login {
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
        let currentState = await store.state()
        guard currentState.isEnabled else {
            return
        }
        let identities = AutoFillCredentialMapper.credentialIdentities(from: items, frecency: frecency)
        try await store.replaceCredentialIdentities(identities)
    }

    public func clearAll() async throws {
        let currentState = await store.state()
        guard currentState.isEnabled else {
            return
        }
        try await store.removeAllCredentialIdentities()
    }
}
