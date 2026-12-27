import Foundation
import Observation
import RealCoffeeKit

enum QuickAccessCopyAction: Equatable, Sendable {
    case primary
    case secret
    case totp(timestampSecs: UInt64?)
}

struct QuickAccessRepromptRequest: Equatable, Sendable {
    let itemId: String
    let itemName: String
    let action: QuickAccessCopyAction
}

@MainActor
@Observable
final class QuickAccessViewModel {
    struct CredentialFieldValue: Equatable, Sendable {
        let label: String
        let value: String
    }

    private struct PendingCopy {
        let version: VaultStore.ItemVersion
        let action: QuickAccessCopyAction
    }

    struct RowTarget {
        let version: VaultStore.ItemVersion
        let presentation: UUID
        let selection: UInt64
    }

    var searchQuery: String = ""
    var selectedItemId: String? {
        didSet {
            if oldValue != selectedItemId || !(oldValue ?? "").utf8.elementsEqual((selectedItemId ?? "").utf8) {
                selectionGeneration &+= 1
                cancelPendingAutoCopyTotp()
                clearReprompt()
            }
        }
    }
    var unlockPassword: String = ""
    var isUnlocking: Bool = false
    var errorMessage: String?
    var toastMessage: String?
    var searchFocusRequestToken: Int = 0
    var passwordFocusRequestToken: Int = 0
    var totpAutoCopyDelaySeconds: TimeInterval = 4.0

    private(set) var hasAttemptedAutoBiometricUnlock: Bool = false
    private(set) var biometricUnlockAttemptCount: Int = 0
    private var presentation: UUID?
    var isPresented: Bool { presentation != nil }
    @ObservationIgnored private weak var activeStore: VaultStore?
    private var pendingCopy: PendingCopy?
    private(set) var isVerifyingReprompt: Bool = false
    var repromptPassword: String = ""

    var pendingReprompt: QuickAccessRepromptRequest? {
        guard let pendingCopy, let store = activeStore,
              let item = currentItem(for: pendingCopy.version, store: store)
        else { return nil }
        return QuickAccessRepromptRequest(itemId: item.id, itemName: item.name, action: pendingCopy.action)
    }

    var hasInvalidatedReprompt: Bool {
        pendingCopy != nil && pendingReprompt == nil
    }

    var onDismiss: (@MainActor () -> Void)?
    var onOpenInMainWindow: (@MainActor (String) -> Void)?
    var onOpenMainWindow: (@MainActor () -> Void)?

    private var totpAutoCopyTask: Task<Void, Never>?
    private(set) var repromptGeneration: UInt64 = 0
    private(set) var selectionGeneration: UInt64 = 0

    func isPresented(in store: VaultStore) -> Bool {
        isPresented && activeStore === store
    }

    func rowTarget(for itemId: String, store: VaultStore) -> RowTarget? {
        guard let presentation, activeStore === store,
              let version = store.itemVersion(for: itemId)
        else { return nil }
        return RowTarget(version: version, presentation: presentation, selection: selectionGeneration)
    }

    func isCurrent(_ target: RowTarget, store: VaultStore) -> Bool {
        activeStore === store
            && presentation == target.presentation
            && selectionGeneration == target.selection
            && store.itemVersion(for: target.version.itemId) == target.version
    }

    func selectRow(_ target: RowTarget, store: VaultStore, performPrimary: Bool) {
        guard isCurrent(target, store: store) else { return }
        selectedItemId = target.version.itemId
        if performPrimary {
            performPrimaryAction(store: store)
        }
    }

    func prepareForPresentation(store: VaultStore) async {
        guard !Task.isCancelled else { return }
        cancelPendingAutoCopyTotp()
        selectionGeneration &+= 1
        activeStore = store
        presentation = UUID()
        searchQuery = ""
        unlockPassword = ""
        errorMessage = nil
        toastMessage = nil
        hasAttemptedAutoBiometricUnlock = false
        clearReprompt()

        switch store.status {
        case .unlocked:
            syncSelection(in: store, preferFirst: true)
            searchFocusRequestToken &+= 1
            store.recordUserActivity()
        case .locked:
            if store.canUnlockWithBiometrics {
                await triggerAutoBiometricUnlockIfNeeded(store: store)
            } else {
                passwordFocusRequestToken &+= 1
            }
        case .signedOut:
            selectedItemId = nil
        }
    }

    func handleDidDismiss() {
        if isPresented {
            cancelPendingAutoCopyTotp()
        }
        presentation = nil
        unlockPassword = ""
        errorMessage = nil
        hasAttemptedAutoBiometricUnlock = false
        clearReprompt()
    }

    func dismiss() {
        handleDidDismiss()
        onDismiss?()
    }

    func triggerAutoBiometricUnlockIfNeeded(store: VaultStore) async {
        guard store.status == .locked,
              store.canUnlockWithBiometrics,
              !hasAttemptedAutoBiometricUnlock,
              !isUnlocking
        else {
            return
        }
        hasAttemptedAutoBiometricUnlock = true
        await unlockWithBiometrics(store: store)
    }

    func unlockWithBiometrics(store: VaultStore) async {
        guard store.canUnlockWithBiometrics, !isUnlocking else {
            return
        }

        isUnlocking = true
        errorMessage = nil
        biometricUnlockAttemptCount += 1
        defer { isUnlocking = false }

        do {
            try await store.unlockWithBiometrics(reason: "Unlock Real Coffee Quick Access")
            unlockPassword = ""
            hasAttemptedAutoBiometricUnlock = false
            syncSelection(in: store, preferFirst: true)
            searchFocusRequestToken &+= 1
        } catch let authError as BiometricAuthError {
            switch authError {
            case .cancelled, .userFallback:
                errorMessage = nil
            case .unavailable(let message), .failed(let message):
                errorMessage = message
            }
            passwordFocusRequestToken &+= 1
        } catch {
            errorMessage = AuthViewModel.describeError(error)
            passwordFocusRequestToken &+= 1
        }
    }

    func unlockWithPassword(store: VaultStore) async {
        guard !unlockPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }

        isUnlocking = true
        errorMessage = nil
        defer { isUnlocking = false }

        do {
            try await store.unlockWithPassword(unlockPassword)
            unlockPassword = ""
            hasAttemptedAutoBiometricUnlock = false
            syncSelection(in: store, preferFirst: true)
            searchFocusRequestToken &+= 1
        } catch {
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    @discardableResult
    func submitRepromptPassword(store: VaultStore) async -> Bool {
        guard !isVerifyingReprompt, validateReprompt(in: store) else { return false }
        guard !repromptPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return false
        }
        let generation = repromptGeneration
        isVerifyingReprompt = true
        errorMessage = nil

        do {
            try await store.verifyMasterPassword(repromptPassword)
        } catch {
            isVerifyingReprompt = false
            if generation == repromptGeneration, validateReprompt(in: store) {
                errorMessage = AuthViewModel.describeError(error)
            }
            return false
        }
        isVerifyingReprompt = false
        return runPendingCopy(generation: generation, store: store)
    }

    @discardableResult
    func submitRepromptBiometrics(store: VaultStore) async -> Bool {
        guard !isVerifyingReprompt, validateReprompt(in: store) else { return false }
        let generation = repromptGeneration
        isVerifyingReprompt = true
        errorMessage = nil

        do {
            try await store.verifyWithBiometrics(reason: "Copy from this item")
        } catch BiometricAuthError.cancelled, BiometricAuthError.userFallback {
            isVerifyingReprompt = false
            if generation == repromptGeneration {
                _ = validateReprompt(in: store)
            }
            return false
        } catch {
            isVerifyingReprompt = false
            if generation == repromptGeneration, validateReprompt(in: store) {
                errorMessage = AuthViewModel.describeError(error)
            }
            return false
        }
        isVerifyingReprompt = false
        return runPendingCopy(generation: generation, store: store)
    }

    private func currentItem(for version: VaultStore.ItemVersion, store: VaultStore) -> FfiVaultItem? {
        guard activeStore === store, selectedItemId == version.itemId,
              store.itemVersion(for: version.itemId) == version
        else { return nil }
        guard let item = store.publishedItem(for: version.itemId), item.deletedDate == nil else { return nil }
        return item
    }

    private func validateReprompt(in store: VaultStore) -> Bool {
        guard !Task.isCancelled, activeStore === store, pendingReprompt != nil else {
            clearReprompt()
            return false
        }
        return true
    }

    private func runPendingCopy(generation: UInt64, store: VaultStore) -> Bool {
        guard generation == repromptGeneration, let request = pendingCopy else { return false }
        clearReprompt()
        guard !Task.isCancelled, let item = currentItem(for: request.version, store: store) else { return false }
        cancelPendingAutoCopyTotp()
        switch request.action {
        case .primary:
            return copyPrimary(of: item, store: store)
        case .secret:
            return copySecret(of: item, store: store)
        case .totp(let timestampSecs):
            return copyTotpCode(of: item, store: store, timestampSecs: timestampSecs)
        }
    }

    func searchResults(in store: VaultStore) -> [FfiVaultItem] {
        guard (activeStore == nil || activeStore === store), store.status == .unlocked else {
            return []
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.search(query: trimmed, includeDeleted: false).map(\.item)
    }

    func updateSearchQuery(_ query: String, in store: VaultStore) {
        guard pendingCopy == nil, activeStore == nil || activeStore === store else {
            return
        }
        searchQuery = query
        syncSelection(in: store, preferFirst: true)
    }

    func syncSelection(in store: VaultStore, preferFirst: Bool = false) {
        let results = searchResults(in: store)
        guard !results.isEmpty else {
            selectedItemId = nil
            return
        }
        if preferFirst || selectedItemId == nil || !results.contains(where: { $0.id == selectedItemId }) {
            selectedItemId = results.first?.id
        }
    }

    func selectedItem(in store: VaultStore, matching results: [FfiVaultItem]? = nil) -> FfiVaultItem? {
        let results = results ?? searchResults(in: store)
        guard let id = selectedItemId ?? results.first?.id,
              activeStore == nil || activeStore === store,
              results.contains(where: { $0.id == id })
        else { return nil }
        return store.publishedItem(for: id)
    }

    func moveSelectionUp(in store: VaultStore) {
        let results = searchResults(in: store)
        guard !results.isEmpty else {
            selectedItemId = nil
            return
        }
        guard let currentId = selectedItemId,
              let index = results.firstIndex(where: { $0.id == currentId })
        else {
            selectedItemId = results.first?.id
            return
        }
        let nextIndex = max(index - 1, 0)
        selectedItemId = results[nextIndex].id
    }

    func moveSelectionDown(in store: VaultStore) {
        let results = searchResults(in: store)
        guard !results.isEmpty else {
            selectedItemId = nil
            return
        }
        guard let currentId = selectedItemId,
              let index = results.firstIndex(where: { $0.id == currentId })
        else {
            selectedItemId = results.first?.id
            return
        }
        let nextIndex = min(index + 1, results.count - 1)
        selectedItemId = results[nextIndex].id
    }

    @discardableResult
    func performPrimaryAction(store: VaultStore) -> Bool {
        guard let item = selectedItem(in: store) else {
            return false
        }
        cancelPendingAutoCopyTotp()
        guard primarySecret(for: item, store: store) != nil || hasTotp(item) else {
            toastMessage = "No copyable credential for \(item.name)"
            return false
        }
        if requestRepromptIfNeeded(for: item, action: .primary, store: store) {
            return false
        }
        return copyPrimary(of: item, store: store)
    }

    @discardableResult
    func copyUsernameOrLabel(store: VaultStore) -> Bool {
        guard let item = selectedItem(in: store) else {
            return false
        }
        cancelPendingAutoCopyTotp()
        let identifier = secondaryIdentifier(for: item, store: store)
        _ = store.copySensitive(identifier.value, forItemId: item.id)
        toastMessage = "Copied \(identifier.label)"
        dismiss()
        return true
    }

    @discardableResult
    func copyPrimarySecret(store: VaultStore) -> Bool {
        guard let item = selectedItem(in: store) else {
            return false
        }
        cancelPendingAutoCopyTotp()
        guard primarySecret(for: item, store: store) != nil else {
            toastMessage = "No password or key for \(item.name)"
            return false
        }
        if requestRepromptIfNeeded(for: item, action: .secret, store: store) {
            return false
        }
        return copySecret(of: item, store: store)
    }

    @discardableResult
    func copyTotp(store: VaultStore, timestampSecs: UInt64? = nil) -> Bool {
        guard let item = selectedItem(in: store) else {
            return false
        }
        cancelPendingAutoCopyTotp()
        guard hasTotp(item) else {
            toastMessage = "No TOTP configured for \(item.name)"
            return false
        }
        if requestRepromptIfNeeded(for: item, action: .totp(timestampSecs: timestampSecs), store: store) {
            return false
        }
        return copyTotpCode(of: item, store: store, timestampSecs: timestampSecs)
    }

    private func requestRepromptIfNeeded(
        for item: FfiVaultItem,
        action: QuickAccessCopyAction,
        store: VaultStore
    ) -> Bool {
        guard VaultSplitViewModel.requiresReprompt(item) else { return false }
        guard let version = store.itemVersion(for: item.id) else { return true }
        selectedItemId = item.id
        repromptGeneration &+= 1
        pendingCopy = PendingCopy(version: version, action: action)
        repromptPassword = ""
        errorMessage = nil
        toastMessage = nil
        passwordFocusRequestToken &+= 1
        return true
    }

    private func clearReprompt() {
        repromptGeneration &+= 1
        pendingCopy = nil
        repromptPassword = ""
    }

    private func copyPrimary(of item: FfiVaultItem, store: VaultStore) -> Bool {
        if let secret = primarySecret(for: item, store: store) {
            guard let version = store.itemVersion(for: item.id) else { return false }
            let selection = selectionGeneration
            let changeCount = store.copySensitive(secret.value, forItemId: item.id)
            let totpFollows = store.autoCopyTotp && hasTotp(item)
            toastMessage = totpFollows ? "Copied \(secret.label) • TOTP follows" : "Copied \(secret.label)"
            dismiss()
            if totpFollows, selection == selectionGeneration {
                scheduleAutoCopyTotp(version: version, store: store, expectedChangeCount: changeCount)
            }
            return true
        }

        if hasTotp(item), let code = try? store.copyTotp(for: item) {
            toastMessage = "Copied TOTP \(code.code)"
            dismiss()
            return true
        }

        toastMessage = "No copyable credential for \(item.name)"
        return false
    }

    private func copySecret(of item: FfiVaultItem, store: VaultStore) -> Bool {
        guard let secret = primarySecret(for: item, store: store) else {
            toastMessage = "No password or key for \(item.name)"
            return false
        }
        _ = store.copySensitive(secret.value, forItemId: item.id)
        toastMessage = "Copied \(secret.label)"
        dismiss()
        return true
    }

    private func copyTotpCode(of item: FfiVaultItem, store: VaultStore, timestampSecs: UInt64?) -> Bool {
        guard let code = try? store.copyTotp(for: item, timestampSecs: timestampSecs) else {
            toastMessage = "No TOTP configured for \(item.name)"
            return false
        }
        toastMessage = "Copied TOTP \(code.code)"
        dismiss()
        return true
    }

    @discardableResult
    func openSelectedInMainWindow(store: VaultStore) -> Bool {
        guard let item = selectedItem(in: store) else {
            dismiss()
            onOpenMainWindow?()
            return false
        }
        store.recordUserActivity()
        dismiss()
        onOpenInMainWindow?(item.id)
        return true
    }

    func openMainWindowOnly() {
        dismiss()
        onOpenMainWindow?()
    }

    func primarySecret(for item: FfiVaultItem, store: VaultStore) -> CredentialFieldValue? {
        switch item.cipherType {
        case .login:
            if let password = item.login?.password, !password.isEmpty {
                return CredentialFieldValue(label: "Password", value: password)
            }
        case .card:
            if let number = item.card?.number, !number.isEmpty {
                return CredentialFieldValue(label: "Card Number", value: number)
            }
            if let code = item.card?.code, !code.isEmpty {
                return CredentialFieldValue(label: "Security Code", value: code)
            }
        case .identity:
            if let email = item.identity?.email, !email.isEmpty {
                return CredentialFieldValue(label: "Email", value: email)
            }
            if let username = item.identity?.username, !username.isEmpty {
                return CredentialFieldValue(label: "Username", value: username)
            }
            if let phone = item.identity?.phone, !phone.isEmpty {
                return CredentialFieldValue(label: "Phone", value: phone)
            }
        case .secureNote, .sshKey, .other:
            if let hiddenField = item.fields.first(where: { $0.fieldType == .hidden && !($0.value ?? "").isEmpty }),
               let value = hiddenField.value {
                return CredentialFieldValue(label: hiddenField.name ?? "Secret", value: value)
            }
            if let notes = item.notes, !notes.isEmpty {
                return CredentialFieldValue(label: "Note", value: notes)
            }
        }

        return nil
    }

    func secondaryIdentifier(for item: FfiVaultItem, store: VaultStore) -> CredentialFieldValue {
        switch item.cipherType {
        case .login:
            if let username = item.login?.username, !username.isEmpty {
                return CredentialFieldValue(label: "Username", value: username)
            }
            if let uri = item.login?.uris.first?.uri, !uri.isEmpty {
                return CredentialFieldValue(label: "Website", value: uri)
            }
        case .card:
            if let cardholder = item.card?.cardholderName, !cardholder.isEmpty {
                return CredentialFieldValue(label: "Cardholder", value: cardholder)
            }
        case .identity:
            if let username = item.identity?.username, !username.isEmpty {
                return CredentialFieldValue(label: "Username", value: username)
            }
            if let email = item.identity?.email, !email.isEmpty {
                return CredentialFieldValue(label: "Email", value: email)
            }
        case .secureNote, .sshKey, .other:
            break
        }

        return CredentialFieldValue(label: "Name", value: item.name)
    }

    func hasTotp(_ item: FfiVaultItem) -> Bool {
        guard let totp = item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !totp.isEmpty
    }

    func cancelPendingAutoCopyTotp() {
        totpAutoCopyTask?.cancel()
        totpAutoCopyTask = nil
    }

    private func scheduleAutoCopyTotp(
        version: VaultStore.ItemVersion,
        store: VaultStore,
        expectedChangeCount: Int
    ) {
        let delay = totpAutoCopyDelaySeconds
        guard delay > 0 else {
            return
        }
        totpAutoCopyTask = Task { [weak self, weak store] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else {
                return
            }
            self?.totpAutoCopyTask = nil
            guard let self, let store,
                  store.clipboardService.changeCount == expectedChangeCount,
                  let item = self.currentItem(for: version, store: store)
            else {
                return
            }
            _ = try? store.copyTotpIfEnabled(for: item)
        }
    }
}
