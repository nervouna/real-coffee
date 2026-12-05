import AuthenticationServices
import Foundation
import Observation
import RealCoffeeKit

@MainActor
protocol CredentialProviderExtensionResponding: AnyObject {
    func completeRequest(withSelectedCredential credential: ASPasswordCredential)
    func completeAssertionRequest(using credential: ASPasskeyAssertionCredential)
    func completeRegistrationRequest(using credential: ASPasskeyRegistrationCredential)
    func cancelRequest(withError error: Error)
    func completeExtensionConfigurationRequest()
}

struct AutoFillPasskeyRequestParameters: Sendable, Equatable {
    let relyingPartyIdentifier: String
    let clientDataHash: Data
    let userVerificationPreference: ASAuthorizationPublicKeyCredentialUserVerificationPreference
    let allowedCredentials: [Data]

    init(
        relyingPartyIdentifier: String,
        clientDataHash: Data,
        userVerificationPreference: ASAuthorizationPublicKeyCredentialUserVerificationPreference = .preferred,
        allowedCredentials: [Data] = []
    ) {
        self.relyingPartyIdentifier = relyingPartyIdentifier
        self.clientDataHash = clientDataHash
        self.userVerificationPreference = userVerificationPreference
        self.allowedCredentials = allowedCredentials
    }

    init(_ parameters: ASPasskeyCredentialRequestParameters) {
        self.relyingPartyIdentifier = parameters.relyingPartyIdentifier
        self.clientDataHash = parameters.clientDataHash
        self.userVerificationPreference = parameters.userVerificationPreference
        self.allowedCredentials = parameters.allowedCredentials
    }
}

@MainActor
@Observable
final class AutoFillViewModel {
    let store: VaultStore
    let configurationFailure: String?
    var serviceIdentifiers: [ASCredentialServiceIdentifier] = []
    var targetUris: [String] = []
    var searchQuery: String = ""
    var masterPassword: String = ""
    var passkeyItemName: String = ""
    var isLoading: Bool = false
    var errorMessage: String?
    var pendingRecordId: String?
    var passkeyParameters: AutoFillPasskeyRequestParameters?
    private(set) var pendingPasskeyAssertionRequest: ASPasskeyCredentialRequest?
    private(set) var pendingPasskeyRegistrationRequest: ASPasskeyCredentialRequest?
    private(set) var excludedCredentialIds: [Data] = []
    private(set) var hasAttemptedAutoBiometrics: Bool = false

    init(store: VaultStore, configurationFailure: String? = nil) {
        self.store = store
        self.configurationFailure = configurationFailure
        self.errorMessage = configurationFailure
    }

    private func failForConfiguration(
        _ message: String,
        responder: any CredentialProviderExtensionResponding
    ) {
        errorMessage = message
        isLoading = false
        responder.cancelRequest(
            withError: NSError(
                domain: ASExtensionErrorDomain,
                code: ASExtensionError.failed.rawValue,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        )
    }

    var isPasskeyRegistrationMode: Bool {
        pendingPasskeyRegistrationRequest != nil
    }

    var isPasskeyAssertionPromptMode: Bool {
        pendingPasskeyAssertionRequest != nil
    }

    var isPasskeyListMode: Bool {
        passkeyParameters != nil
    }

    var passkeyRegistrationRpId: String? {
        (pendingPasskeyRegistrationRequest?.credentialIdentity as? ASPasskeyCredentialIdentity)?.relyingPartyIdentifier
    }

    var passkeyRegistrationUserName: String? {
        (pendingPasskeyRegistrationRequest?.credentialIdentity as? ASPasskeyCredentialIdentity)?.userName
    }

    var passkeyAssertionIdentity: ASPasskeyCredentialIdentity? {
        pendingPasskeyAssertionRequest?.credentialIdentity as? ASPasskeyCredentialIdentity
    }

    var primaryContextDisplayName: String? {
        if let first = serviceIdentifiers.first {
            let raw = first.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                if first.type == .URL,
                   let host = URLComponents(string: raw)?.host,
                   !host.isEmpty {
                    return host
                }
                return raw
            }
        }
        let rpFallback = passkeyRegistrationRpId
            ?? passkeyAssertionIdentity?.relyingPartyIdentifier
            ?? passkeyParameters?.relyingPartyIdentifier
        if let rpFallback {
            let trimmed = rpFallback.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    var activeLoginItems: [FfiVaultItem] {
        guard store.status == .unlocked else {
            return []
        }
        return store.items.filter { $0.deletedDate == nil && $0.cipherType == .login }
    }

    var matchingPasskeys: [FfiVaultPasskeyEntry] {
        guard store.status == .unlocked, let params = passkeyParameters else {
            return []
        }
        return (try? RealCoffeeCore.findMatchingPasskeys(
            activeLoginItems,
            rpId: params.relyingPartyIdentifier,
            allowCredentialIds: params.allowedCredentials
        )) ?? []
    }

    var filteredMatchingPasskeys: [FfiVaultPasskeyEntry] {
        let entries = matchingPasskeys
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return entries
        }
        return entries.filter { entry in
            entry.itemName.localizedCaseInsensitiveContains(trimmed)
                || (entry.username?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || (entry.credential.userName?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || (entry.credential.userDisplayName?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || (entry.credential.rpId?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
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
        requestedRecordId: String? = nil,
        passkeyParameters: AutoFillPasskeyRequestParameters? = nil,
        passkeyAssertionRequest: ASPasskeyCredentialRequest? = nil,
        passkeyRegistrationRequest: ASPasskeyCredentialRequest? = nil,
        excludedCredentialIds: [Data]? = nil,
        responder: any CredentialProviderExtensionResponding
    ) async {
        self.serviceIdentifiers = serviceIdentifiers
        if let configurationFailure {
            failForConfiguration(configurationFailure, responder: responder)
            return
        }

        var resolvedTargetUris = AutoFillCredentialMapper.targetUris(from: serviceIdentifiers)
        let activeRpId = (passkeyRegistrationRequest?.credentialIdentity as? ASPasskeyCredentialIdentity)?.relyingPartyIdentifier
            ?? (passkeyAssertionRequest?.credentialIdentity as? ASPasskeyCredentialIdentity)?.relyingPartyIdentifier
            ?? passkeyParameters?.relyingPartyIdentifier
        if let activeRpId {
            let trimmedRp = activeRpId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRp.isEmpty {
                let rpUri = "https://\(trimmedRp)"
                if !resolvedTargetUris.contains(rpUri) {
                    resolvedTargetUris.append(rpUri)
                }
            }
        }
        self.targetUris = resolvedTargetUris

        self.pendingRecordId = requestedRecordId
        self.passkeyParameters = passkeyParameters
        self.pendingPasskeyAssertionRequest = passkeyAssertionRequest
        self.pendingPasskeyRegistrationRequest = passkeyRegistrationRequest
        if let excludedCredentialIds {
            self.excludedCredentialIds = excludedCredentialIds
        } else if let passkeyRegistrationRequest, #available(macOS 15.0, iOS 18.0, *) {
            self.excludedCredentialIds = passkeyRegistrationRequest.excludedCredentials?.map(\.credentialID) ?? []
        } else {
            self.excludedCredentialIds = []
        }

        if let regIdentity = passkeyRegistrationRequest?.credentialIdentity as? ASPasskeyCredentialIdentity {
            self.passkeyItemName = regIdentity.relyingPartyIdentifier
        } else {
            self.passkeyItemName = ""
        }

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
            await completePendingCredentialIfPresent(responder: responder, allowRepromptAutoComplete: false)
        }
    }

    @discardableResult
    func provideCredentialWithoutUserInteraction(
        for credentialRequest: any ASCredentialRequest,
        responder: any CredentialProviderExtensionResponding
    ) -> Task<Void, Never>? {
        if let configurationFailure {
            failForConfiguration(configurationFailure, responder: responder)
            return nil
        }
        guard store.status == .unlocked else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.userInteractionRequired.rawValue
                )
            )
            return nil
        }

        if credentialRequest.type == .password,
           let passwordIdentity = credentialRequest.credentialIdentity as? ASPasswordCredentialIdentity {
            guard let recordId = passwordIdentity.recordIdentifier,
                  let item = activeLoginItems.first(where: { $0.id == recordId })
            else {
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.credentialIdentityNotFound.rawValue
                    )
                )
                return nil
            }

            if item.reprompt == 1 {
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.userInteractionRequired.rawValue
                    )
                )
                return nil
            }

            select(item, responder: responder)
            return nil
        }

        if credentialRequest.type == .passkeyAssertion,
           let passkeyRequest = credentialRequest as? ASPasskeyCredentialRequest,
           let passkeyIdentity = passkeyRequest.credentialIdentity as? ASPasskeyCredentialIdentity {
            guard let resolved = resolvePasskeyEntry(for: passkeyIdentity) else {
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.credentialIdentityNotFound.rawValue
                    )
                )
                return nil
            }

            if resolved.item.reprompt == 1 {
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.userInteractionRequired.rawValue
                    )
                )
                return nil
            }

            let entry = resolved.entry
            let rpId = passkeyIdentity.relyingPartyIdentifier
            let clientDataHash = passkeyRequest.clientDataHash
            let userHandleFallback = passkeyIdentity.userHandle
            return Task { @MainActor in
                await self.performPasskeyAssertionWithoutUI(
                    entry: entry,
                    relyingParty: rpId,
                    clientDataHash: clientDataHash,
                    userHandleFallback: userHandleFallback,
                    responder: responder
                )
            }
        }

        responder.cancelRequest(
            withError: NSError(
                domain: ASExtensionErrorDomain,
                code: ASExtensionError.failed.rawValue
            )
        )
        return nil
    }

    func unlockWithBiometrics(responder: any CredentialProviderExtensionResponding) async {
        guard store.canUnlockWithBiometrics, !isLoading else {
            return
        }
        isLoading = true
        errorMessage = nil
        var unlocked = false

        do {
            try await store.unlockWithBiometrics(reason: "Unlock Real Coffee to autofill")
            masterPassword = ""
            hasAttemptedAutoBiometrics = false
            unlocked = true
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
        isLoading = false

        if unlocked {
            await completePendingCredentialIfPresent(responder: responder, allowRepromptAutoComplete: true)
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
        var unlocked = false

        do {
            try await store.unlockWithPassword(masterPassword)
            masterPassword = ""
            hasAttemptedAutoBiometrics = false
            unlocked = true
        } catch {
            errorMessage = Self.describeError(error)
        }
        isLoading = false

        if unlocked {
            await completePendingCredentialIfPresent(responder: responder, allowRepromptAutoComplete: true)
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

    func selectPasskey(
        _ entry: FfiVaultPasskeyEntry,
        responder: any CredentialProviderExtensionResponding
    ) async {
        guard store.status == .unlocked, let params = passkeyParameters, !isLoading else {
            return
        }
        await performPasskeyAssertion(
            entry: entry,
            relyingParty: params.relyingPartyIdentifier,
            clientDataHash: params.clientDataHash,
            userHandleFallback: Data(),
            responder: responder
        )
    }

    func confirmPendingPasskeyAssertion(responder: any CredentialProviderExtensionResponding) async {
        guard store.status == .unlocked,
              let request = pendingPasskeyAssertionRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
              !isLoading
        else {
            return
        }
        guard let resolved = resolvePasskeyEntry(for: identity) else {
            pendingPasskeyAssertionRequest = nil
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.credentialIdentityNotFound.rawValue
                )
            )
            return
        }
        await performPasskeyAssertion(
            entry: resolved.entry,
            relyingParty: identity.relyingPartyIdentifier,
            clientDataHash: request.clientDataHash,
            userHandleFallback: identity.userHandle,
            responder: responder
        )
    }

    func registerPasskeyAsNewLogin(responder: any CredentialProviderExtensionResponding) async {
        await registerPasskey(targetItemId: nil, responder: responder)
    }

    func registerPasskey(
        onExistingItem item: FfiVaultItem,
        responder: any CredentialProviderExtensionResponding
    ) async {
        await registerPasskey(targetItemId: item.id, responder: responder)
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
    ) async {
        guard store.status == .unlocked else {
            return
        }

        if let recordId = pendingRecordId,
           let matched = activeLoginItems.first(where: { $0.id == recordId }) {
            if matched.reprompt == 1 && !allowRepromptAutoComplete {
                return
            }
            pendingRecordId = nil
            select(matched, responder: responder)
            return
        }

        if let passkeyRequest = pendingPasskeyAssertionRequest {
            guard let passkeyIdentity = passkeyRequest.credentialIdentity as? ASPasskeyCredentialIdentity else {
                pendingPasskeyAssertionRequest = nil
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.failed.rawValue
                    )
                )
                return
            }
            guard let resolved = resolvePasskeyEntry(for: passkeyIdentity) else {
                pendingPasskeyAssertionRequest = nil
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.credentialIdentityNotFound.rawValue
                    )
                )
                return
            }
            if resolved.item.reprompt == 1 && !allowRepromptAutoComplete {
                return
            }
            await performPasskeyAssertion(
                entry: resolved.entry,
                relyingParty: passkeyIdentity.relyingPartyIdentifier,
                clientDataHash: passkeyRequest.clientDataHash,
                userHandleFallback: passkeyIdentity.userHandle,
                responder: responder
            )
        }
    }

    private func registerPasskey(
        targetItemId: String?,
        responder: any CredentialProviderExtensionResponding
    ) async {
        guard store.status == .unlocked,
              let request = pendingPasskeyRegistrationRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
              !isLoading
        else {
            return
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let trimmedItemName = passkeyItemName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedItemName = trimmedItemName.isEmpty ? identity.relyingPartyIdentifier : trimmedItemName

        let ffiRequest = FfiCreatePasskeyRequest(
            rpId: identity.relyingPartyIdentifier,
            rpName: nil,
            userHandle: identity.userHandle,
            userName: identity.userName,
            userDisplayName: nil,
            clientData: .hash(clientDataHash: request.clientDataHash),
            pubKeyCredParams: request.supportedAlgorithms.map { Int64($0.rawValue) },
            discoverable: true,
            userVerified: true,
            creationDate: nil,
            targetItemId: targetItemId,
            itemName: targetItemId == nil ? resolvedItemName : nil,
            excludeCredentialIds: excludedCredentialIds
        )

        do {
            let outcome = try await store.createPasskey(ffiRequest)
            store.recordUsage(for: outcome.item.id)
            pendingPasskeyRegistrationRequest = nil
            let credential = ASPasskeyRegistrationCredential(
                relyingParty: identity.relyingPartyIdentifier,
                clientDataHash: request.clientDataHash,
                credentialID: outcome.response.credentialIdRaw,
                attestationObject: outcome.response.attestationObject
            )
            responder.completeRegistrationRequest(using: credential)
        } catch let ffiError as FfiError {
            if case .Conflict(let message) = ffiError {
                errorMessage = message
                let code: Int
                if #available(macOS 15.0, iOS 18.0, *) {
                    code = ASExtensionError.matchedExcludedCredential.rawValue
                } else {
                    code = ASExtensionError.failed.rawValue
                }
                responder.cancelRequest(
                    withError: NSError(domain: ASExtensionErrorDomain, code: code)
                )
                return
            }
            errorMessage = Self.describeError(ffiError)
        } catch {
            errorMessage = Self.describeError(error)
        }
    }

    private func performPasskeyAssertion(
        entry: FfiVaultPasskeyEntry,
        relyingParty: String,
        clientDataHash: Data,
        userHandleFallback: Data,
        responder: any CredentialProviderExtensionResponding
    ) async {
        guard !isLoading else {
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let ffiRequest = FfiAssertPasskeyRequest(
            itemId: entry.itemId,
            credentialId: entry.credentialIdRaw,
            rpId: relyingParty,
            clientData: .hash(clientDataHash: clientDataHash),
            userVerified: true
        )

        do {
            let outcome = try await store.assertPasskey(ffiRequest)
            store.recordUsage(for: outcome.item.id)
            pendingPasskeyAssertionRequest = nil
            let credential = ASPasskeyAssertionCredential(
                userHandle: outcome.response.userHandle ?? userHandleFallback,
                relyingParty: relyingParty,
                signature: outcome.response.signature,
                clientDataHash: clientDataHash,
                authenticatorData: outcome.response.authenticatorData,
                credentialID: outcome.response.credentialIdRaw
            )
            responder.completeAssertionRequest(using: credential)
        } catch let ffiError as FfiError {
            if case .NotFound = ffiError {
                pendingPasskeyAssertionRequest = nil
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.credentialIdentityNotFound.rawValue
                    )
                )
                return
            }
            errorMessage = Self.describeError(ffiError)
        } catch {
            errorMessage = Self.describeError(error)
        }
    }

    private func performPasskeyAssertionWithoutUI(
        entry: FfiVaultPasskeyEntry,
        relyingParty: String,
        clientDataHash: Data,
        userHandleFallback: Data,
        responder: any CredentialProviderExtensionResponding
    ) async {
        let ffiRequest = FfiAssertPasskeyRequest(
            itemId: entry.itemId,
            credentialId: entry.credentialIdRaw,
            rpId: relyingParty,
            clientData: .hash(clientDataHash: clientDataHash),
            userVerified: true
        )

        do {
            let outcome = try await store.assertPasskey(ffiRequest)
            store.recordUsage(for: outcome.item.id)
            let credential = ASPasskeyAssertionCredential(
                userHandle: outcome.response.userHandle ?? userHandleFallback,
                relyingParty: relyingParty,
                signature: outcome.response.signature,
                clientDataHash: clientDataHash,
                authenticatorData: outcome.response.authenticatorData,
                credentialID: outcome.response.credentialIdRaw
            )
            responder.completeAssertionRequest(using: credential)
        } catch let ffiError as FfiError {
            let code: Int
            switch ffiError {
            case .VaultLocked, .SignedOut:
                code = ASExtensionError.userInteractionRequired.rawValue
            case .NotFound:
                code = ASExtensionError.credentialIdentityNotFound.rawValue
            default:
                code = ASExtensionError.failed.rawValue
            }
            responder.cancelRequest(
                withError: NSError(domain: ASExtensionErrorDomain, code: code)
            )
        } catch {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.failed.rawValue
                )
            )
        }
    }

    private func resolvePasskeyEntry(
        for identity: ASPasskeyCredentialIdentity
    ) -> (item: FfiVaultItem, entry: FfiVaultPasskeyEntry)? {
        let logins = activeLoginItems
        if let parsed = AutoFillCredentialMapper.parsePasskeyRecordIdentifier(identity.recordIdentifier),
           let item = logins.first(where: { $0.id == parsed.itemId }) {
            let allowIds = [identity.credentialID, parsed.credentialIdRaw].filter { !$0.isEmpty }
            if let matches = try? RealCoffeeCore.findMatchingPasskeys(
                [item],
                rpId: identity.relyingPartyIdentifier,
                allowCredentialIds: allowIds
            ),
               let entry = matches.first {
                return (item, entry)
            }
        }

        let allowIds = identity.credentialID.isEmpty ? [] : [identity.credentialID]
        guard let matches = try? RealCoffeeCore.findMatchingPasskeys(
            logins,
            rpId: identity.relyingPartyIdentifier,
            allowCredentialIds: allowIds
        ),
              let entry = matches.first,
              let item = logins.first(where: { $0.id == entry.itemId })
        else {
            return nil
        }
        return (item, entry)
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
