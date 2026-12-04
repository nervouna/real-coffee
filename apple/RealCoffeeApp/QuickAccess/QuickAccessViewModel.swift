import Foundation
import Observation
import RealCoffeeKit

@MainActor
@Observable
final class QuickAccessViewModel {
    struct CredentialFieldValue: Equatable, Sendable {
        let label: String
        let value: String
    }

    var searchQuery: String = ""
    var selectedItemId: String?
    var unlockPassword: String = ""
    var isUnlocking: Bool = false
    var errorMessage: String?
    var toastMessage: String?
    var searchFocusRequestToken: Int = 0
    var passwordFocusRequestToken: Int = 0
    var totpAutoCopyDelaySeconds: TimeInterval = 4.0

    private(set) var hasAttemptedAutoBiometricUnlock: Bool = false
    private(set) var biometricUnlockAttemptCount: Int = 0
    private(set) var isPresented: Bool = false

    var onDismiss: (@MainActor () -> Void)?
    var onOpenInMainWindow: (@MainActor (String) -> Void)?
    var onOpenMainWindow: (@MainActor () -> Void)?

    private var totpAutoCopyTask: Task<Void, Never>?

    func prepareForPresentation(store: VaultStore) async {
        isPresented = true
        searchQuery = ""
        unlockPassword = ""
        errorMessage = nil
        toastMessage = nil
        hasAttemptedAutoBiometricUnlock = false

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
        isPresented = false
        unlockPassword = ""
        errorMessage = nil
        hasAttemptedAutoBiometricUnlock = false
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

    func searchResults(in store: VaultStore) -> [FfiVaultItem] {
        guard store.status == .unlocked else {
            return []
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.search(query: trimmed, includeDeleted: false).map(\.item)
    }

    func updateSearchQuery(_ query: String, in store: VaultStore) {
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

    func selectedItem(in store: VaultStore) -> FfiVaultItem? {
        let results = searchResults(in: store)
        if let selectedItemId, let match = results.first(where: { $0.id == selectedItemId }) {
            return match
        }
        return results.first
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

        if let secret = primarySecret(for: item, store: store) {
            _ = store.copySensitive(secret.value, forItemId: item.id)
            if store.autoCopyTotp && hasTotp(item) {
                scheduleAutoCopyTotp(for: item, store: store)
                toastMessage = "Copied \(secret.label) • TOTP follows"
            } else {
                toastMessage = "Copied \(secret.label)"
            }
            dismiss()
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
        guard let secret = primarySecret(for: item, store: store) else {
            toastMessage = "No password or key for \(item.name)"
            return false
        }
        _ = store.copySensitive(secret.value, forItemId: item.id)
        toastMessage = "Copied \(secret.label)"
        dismiss()
        return true
    }

    @discardableResult
    func copyTotp(store: VaultStore, timestampSecs: UInt64? = nil) -> Bool {
        guard let item = selectedItem(in: store) else {
            return false
        }
        cancelPendingAutoCopyTotp()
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
        if let apiKey = store.extractApiKeyNote(item) {
            if let secretField = apiKey.fields.first(where: { $0.isSecret && !$0.value.isEmpty }) {
                return CredentialFieldValue(label: secretField.name, value: secretField.value)
            }
            if let firstField = apiKey.fields.first(where: { !$0.value.isEmpty }) {
                return CredentialFieldValue(label: firstField.name, value: firstField.value)
            }
        }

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
        if let apiKey = store.extractApiKeyNote(item) {
            if let nonSecretField = apiKey.fields.first(where: { !$0.isSecret && !$0.value.isEmpty }) {
                return CredentialFieldValue(label: nonSecretField.name, value: nonSecretField.value)
            }
            return CredentialFieldValue(label: "Label", value: item.name)
        }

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

    private func scheduleAutoCopyTotp(for item: FfiVaultItem, store: VaultStore) {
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
            guard !Task.isCancelled, let store else {
                return
            }
            _ = try? store.copyTotpIfEnabled(for: item)
            self?.totpAutoCopyTask = nil
        }
    }
}
