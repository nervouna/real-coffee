import AuthenticationServices
import Foundation
import LocalAuthentication
import Observation
import RealCoffeeKit

@MainActor
protocol CredentialProviderExtensionResponding: AnyObject {
    func completeRequest(withSelectedCredential credential: ASPasswordCredential)
    func completeAssertionRequest(using credential: ASPasskeyAssertionCredential)
    func completeRegistrationRequest(using credential: ASPasskeyRegistrationCredential)
    @available(macOS 15.0, iOS 18.0, *)
    func completeOneTimeCodeRequest(using credential: ASOneTimeCodeCredential)
    func cancelRequest(withError error: Error)
    func completeExtensionConfigurationRequest()
}

struct AutoFillRepromptBiometricOffer: Equatable {
    let title: String
    let systemImage: String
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

struct AutoFillMasterPasswordPrompt: Equatable {
    let itemName: String
}

private struct AutoFillPasskeyAssertionTarget {
    let entry: FfiVaultPasskeyEntry
    let relyingParty: String
    let clientDataHash: Data
    let userHandleFallback: Data
    let preference: ASAuthorizationPublicKeyCredentialUserVerificationPreference
}

enum AutoFillOneTimeCodeTarget: Equatable {
    case list
    case record(String?)
}

private final class AutoFillRefreshWait: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var timer: Task<Void, Never>?
    private var ended = false

    func arm(_ continuation: CheckedContinuation<Void, Never>, timer: Task<Void, Never>) {
        let endedBeforeArming = lock.withLock {
            guard !ended else {
                return true
            }
            self.continuation = continuation
            self.timer = timer
            return false
        }
        if endedBeforeArming {
            timer.cancel()
            continuation.resume()
        }
    }

    func end() {
        let (continuation, timer) = lock.withLock {
            ended = true
            let pending = (self.continuation, self.timer)
            self.continuation = nil
            self.timer = nil
            return pending
        }
        timer?.cancel()
        continuation?.resume()
    }
}

private enum AutoFillSecretAction {
    case password(itemId: String, boundTo: [ASCredentialServiceIdentifier]?)
    case oneTimeCode(itemId: String, boundTo: [ASCredentialServiceIdentifier]?)
    case passkeyAssertion(AutoFillPasskeyAssertionTarget)
    case passkeyRegistration(targetItemId: String?)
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
    private(set) var masterPasswordPrompt: AutoFillMasterPasswordPrompt?
    private(set) var oneTimeCodeTarget: AutoFillOneTimeCodeTarget?
    private(set) var isAwaitingRequestedCredential = false
    nonisolated static let refreshWaitCap: Duration = .milliseconds(1500)
    private let clock: VaultStoreClock
    @ObservationIgnored private var refresh: (token: UInt64, task: Task<Void, Never>)?
    @ObservationIgnored private var refreshCounter: UInt64 = 0
    @ObservationIgnored private var pickTask: Task<Void, Never>?
    private var pendingSecretAction: AutoFillSecretAction?
    private var requestGeneration: UInt64 = 0
    private var promptGeneration: UInt64 = 0
    private var verifiedWithMasterPassword = false
    private var verifiedWithBiometrics = false
    private var verifiedRepromptWithBiometrics = false
    #if os(macOS)
    @ObservationIgnored private var appKeyLink: KeyHandoffHostLink?
    #endif

    private var isRepromptVerified: Bool {
        verifiedWithMasterPassword || verifiedRepromptWithBiometrics
    }

    private var isUserVerified: Bool {
        isRepromptVerified || verifiedWithBiometrics
    }

    init(
        store: VaultStore,
        configurationFailure: String? = nil,
        clock: VaultStoreClock = .live
    ) {
        self.store = store
        self.configurationFailure = configurationFailure
        self.errorMessage = configurationFailure
        self.clock = clock
    }

    #if os(macOS)
    convenience init(
        store: VaultStore,
        configurationFailure: String? = nil,
        clock: VaultStoreClock = .live,
        appKeyLink: KeyHandoffHostLink?
    ) {
        self.init(store: store, configurationFailure: configurationFailure, clock: clock)
        self.appKeyLink = appKeyLink
    }
    #endif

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

    var isOneTimeCodeMode: Bool {
        oneTimeCodeTarget != nil
    }

    var activeLoginItems: [FfiVaultItem] {
        isOneTimeCodeMode ? oneTimeCodeItems : unlockedLoginItems
    }

    private var unlockedLoginItems: [FfiVaultItem] {
        guard store.status == .unlocked else {
            return []
        }
        return store.items.filter { $0.deletedDate == nil && $0.cipherType == .login && !$0.isApiCredential }
    }

    private var oneTimeCodeItems: [FfiVaultItem] {
        unlockedLoginItems.filter(Self.hasOneTimeCode)
    }

    private static func hasOneTimeCode(_ item: FfiVaultItem) -> Bool {
        !(item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private func currentLoginItem(id: String) -> FfiVaultItem? {
        do {
            try store.reloadItemsFromSharedStorage()
        } catch {
            return nil
        }
        return unlockedLoginItems.first { $0.id == id }
    }

    var matchingPasskeys: [FfiVaultPasskeyEntry] {
        guard store.status == .unlocked, let params = passkeyParameters else {
            return []
        }
        return (try? RealCoffeeCore.findMatchingPasskeys(
            store.withoutQuarantinedPasskeys(activeLoginItems),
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
        oneTimeCodeTarget: AutoFillOneTimeCodeTarget? = nil,
        responder: any CredentialProviderExtensionResponding
    ) async {
        guard !Task.isCancelled else {
            return
        }
        invalidatePendingAuthorizations()
        self.oneTimeCodeTarget = oneTimeCodeTarget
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
            let generation = requestGeneration
            isLoading = true
            do {
                try await store.bootstrap()
            } catch {
                guard isLive(generation) else {
                    return
                }
                errorMessage = Self.describeError(error)
            }
            guard isLive(generation) else {
                return
            }
            isLoading = false
        }

        startRefreshIfIdle()

        if store.status == .locked {
            guard await unlockWithAppKey() else {
                return
            }
            if store.status == .locked && store.canUnlockWithBiometrics && !hasAttemptedAutoBiometrics {
                hasAttemptedAutoBiometrics = true
                await unlockWithBiometrics(responder: responder)
                return
            }
        }
        if store.status == .unlocked {
            await completePendingCredentialIfPresent(responder: responder)
        }
    }

    private func unlockWithAppKey() async -> Bool {
        #if os(macOS)
        guard let appKeyLink else {
            return true
        }
        let generation = requestGeneration
        isLoading = true
        _ = await appKeyLink.unlockFromApp { self.isLive(generation) }
        guard isLive(generation) else {
            return false
        }
        isLoading = false
        #endif
        return true
    }

    private func offerKeyToApp(ifNoLockSince lockMark: UInt64) {
        #if os(macOS)
        guard store.status == .unlocked, store.lockArrivals == lockMark else {
            return
        }
        appKeyLink?.offerKeyToApp()
        #endif
    }

    @discardableResult
    func provideCredentialWithoutUserInteraction(
        for credentialRequest: any ASCredentialRequest,
        responder: any CredentialProviderExtensionResponding
    ) -> Task<Void, Never>? {
        invalidatePendingAuthorizations()
        oneTimeCodeTarget = nil
        if let configurationFailure {
            failForConfiguration(configurationFailure, responder: responder)
            return nil
        }
        startRefreshIfIdle()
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
                  let item = currentLoginItem(id: recordId),
                  let login = item.login,
                  Self.isItem(item, boundTo: [passwordIdentity.serviceIdentifier])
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

            releasePassword(of: item, login: login, responder: responder)
            return nil
        }

        if #available(macOS 15.0, iOS 18.0, *),
           credentialRequest.type == .oneTimeCode,
           let oneTimeCodeIdentity = credentialRequest.credentialIdentity as? ASOneTimeCodeCredentialIdentity {
            guard let recordId = oneTimeCodeIdentity.recordIdentifier,
                  let item = currentLoginItem(id: recordId),
                  Self.hasOneTimeCode(item),
                  Self.isItem(item, boundTo: [oneTimeCodeIdentity.serviceIdentifier])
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

            releaseOneTimeCode(of: item, responder: responder)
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

            if resolved.item.reprompt == 1 || passkeyRequest.userVerificationPreference == .required {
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
        let generation = requestGeneration
        let lockMark = store.lockArrivals
        isLoading = true
        errorMessage = nil
        var unlocked = false

        do {
            try await store.unlockWithBiometrics(reason: "Unlock Real Coffee to autofill")
            guard isLive(generation) else {
                return
            }
            offerKeyToApp(ifNoLockSince: lockMark)
            masterPassword = ""
            hasAttemptedAutoBiometrics = false
            unlocked = true
        } catch let authError as BiometricAuthError {
            guard isLive(generation) else {
                return
            }
            switch authError {
            case .cancelled, .userFallback:
                errorMessage = nil
            case .unavailable(let message), .failed(let message):
                errorMessage = message
            }
        } catch {
            guard isLive(generation) else {
                return
            }
            errorMessage = Self.describeError(error)
        }
        isLoading = false

        guard unlocked, store.status == .unlocked else {
            return
        }
        verifiedWithBiometrics = true
        await completePendingCredentialIfPresent(responder: responder)
    }

    func unlockWithPassword(responder: any CredentialProviderExtensionResponding) async {
        guard !masterPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }
        guard !isLoading else {
            return
        }
        let generation = requestGeneration
        let lockMark = store.lockArrivals
        isLoading = true
        errorMessage = nil
        var unlocked = false

        do {
            try await store.unlockWithPassword(masterPassword)
            guard isLive(generation) else {
                return
            }
            offerKeyToApp(ifNoLockSince: lockMark)
            masterPassword = ""
            hasAttemptedAutoBiometrics = false
            unlocked = true
        } catch {
            guard isLive(generation) else {
                return
            }
            errorMessage = Self.describeError(error)
        }
        isLoading = false

        guard unlocked, store.status == .unlocked else {
            return
        }
        verifiedWithMasterPassword = true
        await completePendingCredentialIfPresent(responder: responder)
    }

    func verifyMasterPassword(responder: any CredentialProviderExtensionResponding) async {
        guard masterPasswordPrompt != nil, let action = pendingSecretAction, !isLoading else {
            return
        }
        guard !masterPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }
        let generation = requestGeneration
        let prompt = promptGeneration
        isLoading = true
        errorMessage = nil

        do {
            try await store.verifyMasterPassword(masterPassword)
        } catch {
            guard isLive(generation) else {
                return
            }
            isLoading = false
            if prompt == promptGeneration {
                errorMessage = Self.describeError(error)
            }
            return
        }
        guard isLive(generation) else {
            return
        }
        isLoading = false

        guard prompt == promptGeneration, store.status == .unlocked else {
            return
        }
        verifiedWithMasterPassword = true
        masterPassword = ""
        clearMasterPasswordPrompt()
        await resume(action, responder: responder)
    }

    func repromptBiometricOffer(biometryType: LABiometryType) -> AutoFillRepromptBiometricOffer? {
        guard store.canVerifyWithBiometrics else {
            return nil
        }
        switch biometryType {
        case .faceID:
            return AutoFillRepromptBiometricOffer(title: "Use Face ID", systemImage: "faceid")
        case .touchID:
            return AutoFillRepromptBiometricOffer(title: "Use Touch ID", systemImage: "touchid")
        default:
            return nil
        }
    }

    func verifyRepromptWithBiometrics(responder: any CredentialProviderExtensionResponding) async {
        guard masterPasswordPrompt != nil, let action = pendingSecretAction, !isLoading else {
            return
        }
        let generation = requestGeneration
        let prompt = promptGeneration
        isLoading = true
        errorMessage = nil

        do {
            try await store.verifyWithBiometrics(reason: "Verify it is you to use this item")
        } catch BiometricAuthError.cancelled, BiometricAuthError.userFallback {
            guard isLive(generation) else {
                return
            }
            isLoading = false
            return
        } catch {
            guard isLive(generation) else {
                return
            }
            isLoading = false
            if prompt == promptGeneration {
                errorMessage = Self.describeError(error)
            }
            return
        }
        guard isLive(generation) else {
            return
        }
        isLoading = false

        guard prompt == promptGeneration, store.status == .unlocked else {
            return
        }
        verifiedRepromptWithBiometrics = true
        clearMasterPasswordPrompt()
        await resume(action, responder: responder)
    }

    @discardableResult
    func select(
        _ item: FfiVaultItem,
        responder: any CredentialProviderExtensionResponding
    ) -> Task<Void, Never>? {
        guard !isAwaitingRequestedCredential, !isLoading || pickTask != nil else {
            return nil
        }
        cancelPendingPick()
        let itemId = item.id
        guard refresh != nil else {
            completePick(itemId: itemId, responder: responder)
            return nil
        }
        let generation = requestGeneration
        isLoading = true
        let task = Task { @MainActor in
            await self.waitForRefresh()
            guard self.isLive(generation) else {
                return
            }
            self.pickTask = nil
            self.isLoading = false
            self.completePick(itemId: itemId, responder: responder)
        }
        pickTask = task
        return task
    }

    func abandonPendingCompletions() {
        invalidatePendingAuthorizations()
    }

    private func cancelPendingPick() {
        guard let pickTask else {
            return
        }
        pickTask.cancel()
        self.pickTask = nil
        isLoading = false
    }

    private func completePick(itemId: String, responder: any CredentialProviderExtensionResponding) {
        if isOneTimeCodeMode {
            provideOneTimeCode(itemId: itemId, boundTo: nil, responder: responder)
            return
        }
        select(itemId: itemId, boundTo: nil, responder: responder)
    }

    private func startRefreshIfIdle() {
        guard refresh == nil, store.status != .signedOut else {
            return
        }
        refreshCounter &+= 1
        let token = refreshCounter
        let store = store
        let task = Task { @MainActor [weak self] in
            _ = try? await store.refreshIfChanged()
            if let self, self.refresh?.token == token {
                self.refresh = nil
            }
        }
        refresh = (token, task)
    }

    private func waitForRefresh() async {
        guard let running = refresh?.task else {
            return
        }
        let sleep = clock.sleep
        let wait = AutoFillRefreshWait()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let timer = Task {
                    try? await sleep(Self.refreshWaitCap)
                    wait.end()
                }
                wait.arm(continuation, timer: timer)
                Task {
                    await running.value
                    wait.end()
                }
            }
        } onCancel: {
            wait.end()
        }
    }

    private func select(
        itemId: String,
        boundTo services: [ASCredentialServiceIdentifier]?,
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

        guard let item = currentLoginItem(id: itemId), Self.isItem(item, boundTo: services) else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.credentialIdentityNotFound.rawValue
                )
            )
            return
        }

        guard let login = item.login else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.userInteractionRequired.rawValue
                )
            )
            return
        }

        if item.reprompt == 1 && !isRepromptVerified {
            requestMasterPassword(for: .password(itemId: item.id, boundTo: services), itemName: item.name)
            return
        }

        releasePassword(of: item, login: login, responder: responder)
    }

    private func releasePassword(
        of item: FfiVaultItem,
        login: FfiVaultLogin,
        responder: any CredentialProviderExtensionResponding
    ) {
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

    private func provideOneTimeCode(
        itemId: String,
        boundTo services: [ASCredentialServiceIdentifier]?,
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
        guard #available(macOS 15.0, iOS 18.0, *),
              let item = currentLoginItem(id: itemId),
              Self.hasOneTimeCode(item),
              Self.isItem(item, boundTo: services)
        else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.credentialIdentityNotFound.rawValue
                )
            )
            return
        }

        if item.reprompt == 1 && !isRepromptVerified {
            requestMasterPassword(for: .oneTimeCode(itemId: item.id, boundTo: services), itemName: item.name)
            return
        }

        releaseOneTimeCode(of: item, responder: responder)
    }

    @available(macOS 15.0, iOS 18.0, *)
    private func releaseOneTimeCode(
        of item: FfiVaultItem,
        responder: any CredentialProviderExtensionResponding
    ) {
        let timestamp = UInt64(max(0, clock.now().timeIntervalSince1970))
        guard let code = (try? store.totpCode(for: item, timestampSecs: timestamp)) ?? nil else {
            responder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.failed.rawValue
                )
            )
            return
        }
        store.recordUsage(for: item.id)
        responder.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: code.code))
    }

    func selectPasskey(
        _ entry: FfiVaultPasskeyEntry,
        responder: any CredentialProviderExtensionResponding
    ) async {
        guard store.status == .unlocked, let params = passkeyParameters, !isLoading else {
            return
        }
        await performPasskeyAssertion(
            AutoFillPasskeyAssertionTarget(
                entry: entry,
                relyingParty: params.relyingPartyIdentifier,
                clientDataHash: params.clientDataHash,
                userHandleFallback: Data(),
                preference: params.userVerificationPreference
            ),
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
            AutoFillPasskeyAssertionTarget(
                entry: resolved.entry,
                relyingParty: identity.relyingPartyIdentifier,
                clientDataHash: request.clientDataHash,
                userHandleFallback: identity.userHandle,
                preference: request.userVerificationPreference
            ),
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
        invalidatePendingAuthorizations()
        responder.cancelRequest(
            withError: NSError(
                domain: ASExtensionErrorDomain,
                code: ASExtensionError.userCanceled.rawValue
            )
        )
    }

    private func isLive(_ generation: UInt64) -> Bool {
        !Task.isCancelled && generation == requestGeneration
    }

    private func invalidatePendingAuthorizations() {
        requestGeneration &+= 1
        cancelPendingPick()
        isAwaitingRequestedCredential = false
        isLoading = false
        verifiedWithMasterPassword = false
        verifiedWithBiometrics = false
        verifiedRepromptWithBiometrics = false
        masterPassword = ""
        clearMasterPasswordPrompt()
    }

    private func requestMasterPassword(for action: AutoFillSecretAction, itemName: String) {
        promptGeneration &+= 1
        pendingSecretAction = action
        masterPassword = ""
        masterPasswordPrompt = AutoFillMasterPasswordPrompt(itemName: itemName)
    }

    private func clearMasterPasswordPrompt() {
        promptGeneration &+= 1
        pendingSecretAction = nil
        masterPasswordPrompt = nil
    }

    private func resume(
        _ action: AutoFillSecretAction,
        responder: any CredentialProviderExtensionResponding
    ) async {
        switch action {
        case .password(let itemId, let services):
            select(itemId: itemId, boundTo: services, responder: responder)
        case .oneTimeCode(let itemId, let services):
            provideOneTimeCode(itemId: itemId, boundTo: services, responder: responder)
        case .passkeyAssertion(let target):
            await performPasskeyAssertion(target, responder: responder)
        case .passkeyRegistration(let targetItemId):
            await registerPasskey(targetItemId: targetItemId, responder: responder)
        }
    }

    private func authorizeSecretUse(
        _ action: AutoFillSecretAction,
        itemName: String,
        reprompt: Bool,
        preference: ASAuthorizationPublicKeyCredentialUserVerificationPreference
    ) async -> Bool? {
        if reprompt && !isRepromptVerified {
            requestMasterPassword(for: action, itemName: itemName)
            return nil
        }
        if isUserVerified || preference == .discouraged {
            return isUserVerified
        }
        let generation = requestGeneration
        let reason: String
        if case .passkeyRegistration = action {
            reason = "Verify it is you before Real Coffee saves a passkey"
        } else {
            reason = "Verify it is you before Real Coffee signs with a passkey"
        }
        let passedBiometrics = await verifyUserWithBiometrics(reason: reason)
        guard isLive(generation), store.status == .unlocked else {
            return nil
        }
        if passedBiometrics {
            verifiedWithBiometrics = true
            return true
        }
        requestMasterPassword(for: action, itemName: itemName)
        return nil
    }

    private func verifyUserWithBiometrics(reason: String) async -> Bool {
        let authenticator = store.biometricAuthenticator
        let allowFallback = store.allowDevicePasscodeFallback
        guard authenticator.isBiometricAvailable(allowDevicePasscodeFallback: allowFallback) else {
            return false
        }
        do {
            try await authenticator.authenticate(reason: reason, allowDevicePasscodeFallback: allowFallback)
            return true
        } catch {
            return false
        }
    }

    private static func isItem(
        _ item: FfiVaultItem,
        boundTo services: [ASCredentialServiceIdentifier]?
    ) -> Bool {
        guard let services else {
            return true
        }
        return services.contains { AutoFillCredentialMapper.serviceIdentifier($0, matches: item) }
    }

    private func requiresReprompt(itemId: String) -> Bool {
        guard let item = store.items.first(where: { $0.id == itemId }) else {
            return true
        }
        return item.reprompt == 1
    }

    private var hasPendingCompletion: Bool {
        if pendingSecretAction != nil || pendingRecordId != nil || pendingPasskeyAssertionRequest != nil {
            return true
        }
        if case .record = oneTimeCodeTarget {
            return true
        }
        return false
    }

    private func completePendingCredentialIfPresent(
        responder: any CredentialProviderExtensionResponding
    ) async {
        guard store.status == .unlocked else {
            return
        }

        if refresh != nil && hasPendingCompletion {
            let generation = requestGeneration
            cancelPendingPick()
            isLoading = true
            isAwaitingRequestedCredential = true
            await waitForRefresh()
            if generation == requestGeneration {
                isAwaitingRequestedCredential = false
                isLoading = false
            }
            guard isLive(generation), store.status == .unlocked else {
                return
            }
        }

        if let action = pendingSecretAction {
            masterPassword = ""
            clearMasterPasswordPrompt()
            await resume(action, responder: responder)
            return
        }

        if case .record(let recordId) = oneTimeCodeTarget {
            oneTimeCodeTarget = .list
            guard let recordId else {
                responder.cancelRequest(
                    withError: NSError(
                        domain: ASExtensionErrorDomain,
                        code: ASExtensionError.credentialIdentityNotFound.rawValue
                    )
                )
                return
            }
            provideOneTimeCode(itemId: recordId, boundTo: serviceIdentifiers, responder: responder)
            return
        }

        if let recordId = pendingRecordId,
           let matched = activeLoginItems.first(where: { $0.id == recordId }) {
            pendingRecordId = nil
            select(itemId: matched.id, boundTo: serviceIdentifiers, responder: responder)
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
            await performPasskeyAssertion(
                AutoFillPasskeyAssertionTarget(
                    entry: resolved.entry,
                    relyingParty: passkeyIdentity.relyingPartyIdentifier,
                    clientDataHash: passkeyRequest.clientDataHash,
                    userHandleFallback: passkeyIdentity.userHandle,
                    preference: passkeyRequest.userVerificationPreference
                ),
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

        let generation = requestGeneration
        isLoading = true
        errorMessage = nil

        let trimmedItemName = passkeyItemName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedItemName = trimmedItemName.isEmpty ? identity.relyingPartyIdentifier : trimmedItemName
        let promptItemName = targetItemId
            .flatMap { id in activeLoginItems.first(where: { $0.id == id })?.name }
            ?? resolvedItemName

        let verification = await authorizeSecretUse(
            .passkeyRegistration(targetItemId: targetItemId),
            itemName: promptItemName,
            reprompt: false,
            preference: request.userVerificationPreference
        )
        guard isLive(generation) else {
            return
        }
        guard let userVerified = verification else {
            isLoading = false
            return
        }

        let ticket = store.beginPasskeyRegistration(
            userHandle: identity.userHandle,
            attachesToExistingItem: targetItemId != nil
        )
        let ffiRequest = FfiCreatePasskeyRequest(
            rpId: identity.relyingPartyIdentifier,
            rpName: nil,
            userHandle: identity.userHandle,
            userName: identity.userName,
            userDisplayName: nil,
            clientData: .hash(clientDataHash: request.clientDataHash),
            pubKeyCredParams: request.supportedAlgorithms.map { Int64($0.rawValue) },
            discoverable: true,
            userVerified: userVerified,
            creationDate: ticket.creationDate,
            targetItemId: targetItemId,
            itemName: targetItemId == nil ? resolvedItemName : nil,
            excludeCredentialIds: excludedCredentialIds
        )

        let outcome: FfiCreatePasskeyOutcome
        do {
            outcome = try await store.createPasskey(ffiRequest)
        } catch FfiError.Conflict(let message) {
            store.endPasskeyRegistration(ticket)
            guard isLive(generation) else {
                return
            }
            isLoading = false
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
        } catch {
            await abandonPasskeyRegistration(ticket, createdCredentialId: nil, startedIn: generation, failure: error)
            return
        }

        guard isLive(generation) else {
            await abandonPasskeyRegistration(
                ticket,
                createdCredentialId: outcome.response.credentialIdRaw,
                startedIn: generation,
                failure: nil
            )
            return
        }
        store.endPasskeyRegistration(ticket)
        isLoading = false
        store.recordUsage(for: outcome.item.id)
        pendingPasskeyRegistrationRequest = nil
        let credential = ASPasskeyRegistrationCredential(
            relyingParty: identity.relyingPartyIdentifier,
            clientDataHash: request.clientDataHash,
            credentialID: outcome.response.credentialIdRaw,
            attestationObject: outcome.response.attestationObject
        )
        responder.completeRegistrationRequest(using: credential)
        await store.refreshCredentialIdentities()
    }

    private func abandonPasskeyRegistration(
        _ ticket: PasskeyRegistrationTicket,
        createdCredentialId: Data?,
        startedIn generation: UInt64,
        failure: Error?
    ) async {
        let endedIn = requestGeneration
        let cleanup = await store.abandonPasskeyRegistration(ticket, createdCredentialId: createdCredentialId)
        guard requestGeneration == endedIn else {
            return
        }
        let report: String?
        if case .failed(let cleanupError) = cleanup {
            report = "The passkey could not be removed from the vault and will not be offered until it is: \(Self.describeError(cleanupError))"
        } else if isLive(generation) {
            report = failure.map(Self.describeError)
        } else {
            report = nil
        }
        if endedIn == generation {
            isLoading = false
        }
        if let report {
            errorMessage = report
        }
    }

    private func performPasskeyAssertion(
        _ target: AutoFillPasskeyAssertionTarget,
        responder: any CredentialProviderExtensionResponding
    ) async {
        guard !isLoading else {
            return
        }
        let generation = requestGeneration
        isLoading = true
        errorMessage = nil

        let verification = await authorizeSecretUse(
            .passkeyAssertion(target),
            itemName: target.entry.itemName,
            reprompt: requiresReprompt(itemId: target.entry.itemId),
            preference: target.preference
        )
        guard isLive(generation) else {
            return
        }
        guard let userVerified = verification else {
            isLoading = false
            return
        }

        let ffiRequest = FfiAssertPasskeyRequest(
            itemId: target.entry.itemId,
            credentialId: target.entry.credentialIdRaw,
            rpId: target.relyingParty,
            clientData: .hash(clientDataHash: target.clientDataHash),
            userVerified: userVerified
        )

        do {
            let outcome = try await store.assertPasskey(ffiRequest)
            guard isLive(generation) else {
                return
            }
            isLoading = false
            store.recordUsage(for: outcome.item.id)
            pendingPasskeyAssertionRequest = nil
            let credential = ASPasskeyAssertionCredential(
                userHandle: outcome.response.userHandle ?? target.userHandleFallback,
                relyingParty: target.relyingParty,
                signature: outcome.response.signature,
                clientDataHash: target.clientDataHash,
                authenticatorData: outcome.response.authenticatorData,
                credentialID: outcome.response.credentialIdRaw
            )
            responder.completeAssertionRequest(using: credential)
        } catch let ffiError as FfiError {
            guard isLive(generation) else {
                return
            }
            isLoading = false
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
            guard isLive(generation) else {
                return
            }
            isLoading = false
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
            userVerified: false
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
        let logins = store.withoutQuarantinedPasskeys(activeLoginItems)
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
