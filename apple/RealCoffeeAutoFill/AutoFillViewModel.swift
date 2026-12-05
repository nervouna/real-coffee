import AuthenticationServices
import Foundation
import Observation
import RealCoffeeKit

@MainActor
protocol CredentialProviderExtensionResponding: AnyObject {
    func completeRequest(withSelectedCredential credential: ASPasswordCredential)
    func cancelRequest(withError error: Error)
    func completeExtensionConfigurationRequest()
}

@MainActor
@Observable
final class AutoFillViewModel {
    let store: VaultStore
    var serviceIdentifiers: [ASCredentialServiceIdentifier] = []
    var targetUris: [String] = []
    var searchQuery: String = ""
    var masterPassword: String = ""
    var isLoading: Bool = false
    var errorMessage: String?
    var pendingRecordId: String?
    private(set) var hasAttemptedAutoBiometrics: Bool = false

    init(store: VaultStore) {
        self.store = store
    }

    var primaryContextDisplayName: String? {
        guard let first = serviceIdentifiers.first else {
            return nil
        }
        let raw = first.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return nil
        }
        if first.type == .URL,
           let host = URLComponents(string: raw)?.host,
           !host.isEmpty {
            return host
        }
        return raw
    }

    var activeLoginItems: [FfiVaultItem] {
        guard store.status == .unlocked else {
            return []
        }
        return store.items.filter { $0.deletedDate == nil && $0.cipherType == .login }
    }

    var matchedItems: [FfiVaultItem] {
        guard store.status == .unlocked, !targetUris.isEmpty else {
            return []
        }
        let logins = activeLoginItems
        var seenIds = Set<String>()
        var ranked: [FfiVaultItem] = []
        for uri in targetUris {
            for item in RealCoffeeCore.matchingItems(logins, targetUri: uri) {
                if seenIds.insert(item.id).inserted {
                    ranked.append(item)
                }
            }
        }
        return ranked
    }

    var otherItems: [FfiVaultItem] {
        guard store.status == .unlocked else {
            return []
        }
        let matchedIds = Set(matchedItems.map(\.id))
        let remaining = activeLoginItems.filter { !matchedIds.contains($0.id) }
        guard !remaining.isEmpty else {
            return []
        }
        let options = FfiSearchOptions(
            query: "",
            contextUri: nil,
            folders: store.folders,
            frecency: store.frecency,
            nowUnixSecs: Int64(Date.now.timeIntervalSince1970),
            defaultUriMatchMode: .baseDomain,
            includeDeleted: false
        )
        return RealCoffeeCore.searchItemsWithOptions(remaining, options: options).map(\.item)
    }

    var searchResultItems: [FfiVaultItem] {
        guard store.status == .unlocked else {
            return []
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return matchedItems + otherItems
        }
        let options = FfiSearchOptions(
            query: trimmed,
            contextUri: targetUris.first,
            folders: store.folders,
            frecency: store.frecency,
            nowUnixSecs: Int64(Date.now.timeIntervalSince1970),
            defaultUriMatchMode: .baseDomain,
            includeDeleted: false
        )
        return RealCoffeeCore.searchItemsWithOptions(activeLoginItems, options: options).map(\.item)
    }

    func prepare(
        serviceIdentifiers: [ASCredentialServiceIdentifier],
        requestedRecordId: String?,
        responder: any CredentialProviderExtensionResponding
    ) async {
        self.serviceIdentifiers = serviceIdentifiers
        self.targetUris = AutoFillCredentialMapper.targetUris(from: serviceIdentifiers)
        self.pendingRecordId = requestedRecordId
        self.searchQuery = ""
        self.errorMessage = nil
        self.hasAttemptedAutoBiometrics = false

        if store.status == .signedOut {
            isLoading = true
            do {
                try await store.bootstrap()
            } catch {
                errorMessage = Self.describeError(error)
            }
            isLoading = false
        }

        if store.status == .locked && store.canUnlockWithBiometrics && !hasAttemptedAutoBiometrics {
            hasAttemptedAutoBiometrics = true
            await unlockWithBiometrics(responder: responder)
        } else if store.status == .unlocked {
            completePendingCredentialIfPresent(responder: responder, allowRepromptAutoComplete: false)
        }
    }

    func provideCredentialWithoutUserInteraction(
        for credentialRequest: any ASCredentialRequest,
        responder: any CredentialProviderExtensionResponding
    ) {
        guard store.status == .unlocked else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.userInteractionRequired.rawValue
                )
            )
            return
        }

        guard credentialRequest.type == .password,
              let passwordIdentity = credentialRequest.credentialIdentity as? ASPasswordCredentialIdentity
        else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.failed.rawValue
                )
            )
            return
        }

        guard let recordId = passwordIdentity.recordIdentifier,
              let item = activeLoginItems.first(where: { $0.id == recordId })
        else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.credentialIdentityNotFound.rawValue
                )
            )
            return
        }

        if item.reprompt == 1 {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.userInteractionRequired.rawValue
                )
            )
            return
        }

        select(item, responder: responder)
    }

    func unlockWithBiometrics(responder: any CredentialProviderExtensionResponding) async {
        guard store.canUnlockWithBiometrics, !isLoading else {
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            try await store.unlockWithBiometrics(reason: "Unlock Real Coffee to autofill")
            masterPassword = ""
            hasAttemptedAutoBiometrics = false
            completePendingCredentialIfPresent(responder: responder, allowRepromptAutoComplete: true)
        } catch let authError as BiometricAuthError {
            switch authError {
            case .cancelled, .userFallback:
                errorMessage = nil
            case .unavailable(let message), .failed(let message):
                errorMessage = message
            }
        } catch {
            errorMessage = Self.describeError(error)
        }
    }

    func unlockWithPassword(responder: any CredentialProviderExtensionResponding) async {
        guard !masterPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }
        guard !isLoading else {
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            try await store.unlockWithPassword(masterPassword)
            masterPassword = ""
            hasAttemptedAutoBiometrics = false
            completePendingCredentialIfPresent(responder: responder, allowRepromptAutoComplete: true)
        } catch {
            errorMessage = Self.describeError(error)
        }
    }

    func select(_ item: FfiVaultItem, responder: any CredentialProviderExtensionResponding) {
        guard store.status == .unlocked, let login = item.login else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.userInteractionRequired.rawValue
                )
            )
            return
        }

        let copiedTotp = (try? store.copyTotpIfEnabled(for: item)) ?? nil
        if copiedTotp == nil {
            store.recordUsage(for: item.id)
        }

        let credential = ASPasswordCredential(
            user: login.username ?? "",
            password: login.password ?? ""
        )
        responder.completeRequest(withSelectedCredential: credential)
    }

    func cancel(responder: any CredentialProviderExtensionResponding) {
        responder.cancelRequest(
            withError: NSError(
                domain: ASExtensionErrorDomain,
                code: ASExtensionError.userCanceled.rawValue
            )
        )
    }

    private func completePendingCredentialIfPresent(
        responder: any CredentialProviderExtensionResponding,
        allowRepromptAutoComplete: Bool
    ) {
        guard let recordId = pendingRecordId,
              store.status == .unlocked,
              let matched = activeLoginItems.first(where: { $0.id == recordId })
        else {
            return
        }
        if matched.reprompt == 1 && !allowRepromptAutoComplete {
            return
        }
        pendingRecordId = nil
        select(matched, responder: responder)
    }

    private static func describeError(_ error: Error) -> String {
        if let ffiError = error as? FfiError {
            switch ffiError {
            case .InvalidInput(let message): return message
            case .Crypto(let message): return "Crypto error: \(message)"
            case .Network(let message): return "Network error: \(message)"
            case .Auth(let message): return message
            case .Api(let status, let message): return "Server error (\(status)): \(message)"
            case .Storage(let message): return "Storage error: \(message)"
            case .Serialization(let message): return "Serialization error: \(message)"
            case .VaultLocked: return "Vault is locked."
            case .SignedOut: return "You are signed out."
            case .Conflict(let message): return "Conflict: \(message)"
            case .NotFound(let message): return "Not found: \(message)"
            }
        }
        if let bioError = error as? BiometricAuthError {
            switch bioError {
            case .unavailable(let message), .failed(let message): return message
            case .cancelled:
                #if os(iOS)
                return "Face ID cancelled."
                #else
                return "Touch ID cancelled."
                #endif
            case .userFallback: return "Enter master password to unlock."
            }
        }
        return error.localizedDescription
    }
}
