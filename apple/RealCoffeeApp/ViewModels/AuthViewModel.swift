import Foundation
import Observation
import RealCoffeeKit

@MainActor
@Observable
final class AuthViewModel {
    static let defaultServerUrl = "https://vault.bitwarden.com"
    private static let rememberedServerUrlKey = "realcoffee.rememberedServerUrl"
    private static let rememberedEmailKey = "realcoffee.rememberedEmail"

    var serverUrl: String = AuthViewModel.defaultServerUrl
    var email: String = ""
    var masterPassword: String = ""
    var unlockPassword: String = ""
    var isLoading: Bool = false
    var errorMessage: String?
    var isTwoFactorSheetPresented: Bool = false
    var twoFactorChallenge: FfiTwoFactorChallenge?
    var selectedTwoFactorProvider: FfiTwoFactorProvider = .authenticator
    var twoFactorCode: String = ""
    var rememberDevice: Bool = true
    private(set) var hasAttemptedAutoBiometricUnlock: Bool = false
    private(set) var biometricUnlockAttemptCount: Int = 0
    private var isBiometricUnlockInFlight = false

    func loadRememberedAccount(from defaults: UserDefaults) {
        if let savedServer = defaults.string(forKey: Self.rememberedServerUrlKey),
           !savedServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            serverUrl = savedServer
        }
        if let savedEmail = defaults.string(forKey: Self.rememberedEmailKey),
           !savedEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            email = savedEmail
        }
    }

    func saveRememberedAccount(to defaults: UserDefaults) {
        let trimmedUrl = serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUrl.isEmpty {
            defaults.set(trimmedUrl, forKey: Self.rememberedServerUrlKey)
        }
        if !trimmedEmail.isEmpty {
            defaults.set(trimmedEmail, forKey: Self.rememberedEmailKey)
        }
    }

    func syncFromStore(_ store: VaultStore) {
        if let baseUrl = store.baseUrl, !baseUrl.isEmpty {
            serverUrl = baseUrl
        }
        if let storedEmail = store.email, !storedEmail.isEmpty {
            email = storedEmail
        }
        if store.status != .locked {
            hasAttemptedAutoBiometricUnlock = false
        }
    }

    func resetLockPresentationState() {
        hasAttemptedAutoBiometricUnlock = false
        errorMessage = nil
        unlockPassword = ""
    }

    func signIn(store: VaultStore) async {
        let trimmedUrl = serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUrl.isEmpty else {
            errorMessage = "Enter your Vaultwarden server URL."
            return
        }
        guard !trimmedEmail.isEmpty else {
            errorMessage = "Enter your account email."
            return
        }
        guard !masterPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let outcome = try await store.signIn(
                baseUrl: trimmedUrl,
                email: trimmedEmail,
                masterPassword: masterPassword,
                syncAfterSignIn: true
            )
            switch outcome {
            case .unlocked:
                masterPassword = ""
                twoFactorCode = ""
                twoFactorChallenge = nil
                isTwoFactorSheetPresented = false
            case .twoFactorRequired(let challenge):
                twoFactorChallenge = challenge
                selectedTwoFactorProvider = challenge.providers.first ?? .authenticator
                twoFactorCode = ""
                isTwoFactorSheetPresented = true
            }
        } catch {
            errorMessage = Self.describeError(error)
        }
    }

    func submitTwoFactor(store: VaultStore) async {
        let trimmedCode = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty else {
            errorMessage = "Enter your two-factor verification code."
            return
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let outcome = try await store.signIn(
                baseUrl: serverUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                masterPassword: masterPassword,
                twoFactorCode: trimmedCode,
                twoFactorProvider: selectedTwoFactorProvider,
                rememberDevice: rememberDevice,
                syncAfterSignIn: true
            )
            switch outcome {
            case .unlocked:
                masterPassword = ""
                twoFactorCode = ""
                twoFactorChallenge = nil
                isTwoFactorSheetPresented = false
            case .twoFactorRequired(let challenge):
                twoFactorChallenge = challenge
                errorMessage = challenge.errorDescription ?? "Two-factor verification required."
            }
        } catch {
            errorMessage = Self.describeError(error)
        }
    }

    func cancelTwoFactor() {
        isTwoFactorSheetPresented = false
        twoFactorCode = ""
        twoFactorChallenge = nil
    }

    func unlockWithPassword(store: VaultStore) async {
        guard !unlockPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            try await store.unlockWithPassword(unlockPassword)
            unlockPassword = ""
            hasAttemptedAutoBiometricUnlock = false
        } catch {
            errorMessage = Self.describeError(error)
        }
    }

    func unlockWithBiometrics(store: VaultStore) async {
        guard store.canUnlockWithBiometrics else {
            return
        }

        isLoading = true
        errorMessage = nil
        biometricUnlockAttemptCount += 1
        isBiometricUnlockInFlight = true
        defer {
            isLoading = false
            isBiometricUnlockInFlight = false
        }

        do {
            try await store.unlockWithBiometrics(reason: "Unlock your Real Coffee vault")
            unlockPassword = ""
            hasAttemptedAutoBiometricUnlock = false
        } catch let authError as BiometricAuthError {
            switch authError {
            case .cancelled, .userFallback:
                errorMessage = nil
            case .unavailable(let message), .failed(let message):
                errorMessage = message
            }
            hasAttemptedAutoBiometricUnlock = true
        } catch KeychainStoreError.interactionNotAllowed {
            errorMessage = nil
            hasAttemptedAutoBiometricUnlock = false
        } catch {
            errorMessage = Self.describeError(error)
            hasAttemptedAutoBiometricUnlock = true
        }
    }

    func triggerAutoBiometricUnlockIfNeeded(store: VaultStore) async {
        guard store.status == .locked,
              store.canUnlockWithBiometrics,
              !hasAttemptedAutoBiometricUnlock,
              !isLoading
        else {
            return
        }
        hasAttemptedAutoBiometricUnlock = true
        await unlockWithBiometrics(store: store)
    }

    func applicationDidResignActive() {
        guard !isBiometricUnlockInFlight else {
            return
        }
        hasAttemptedAutoBiometricUnlock = false
    }

    static func providerDisplayName(_ provider: FfiTwoFactorProvider) -> String {
        switch provider {
        case .authenticator: return "Authenticator App"
        case .email: return "Email"
        case .duo: return "Duo"
        case .yubiKey: return "YubiKey"
        case .u2f: return "U2F"
        case .remember: return "Remembered Device"
        case .organizationDuo: return "Organization Duo"
        case .webAuthn: return "WebAuthn"
        case .recoveryCode: return "Recovery Code"
        case .other(let code): return "Provider \(code)"
        }
    }

    static func describeError(_ error: Error) -> String {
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
        if let keychainError = error as? KeychainStoreError {
            switch keychainError {
            case .osStatus(let status): return "The keychain could not complete the request (status \(status))."
            case .interactionNotAllowed: return "The keychain needs the app to be in front. Try again."
            case .unexpectedResult: return "The keychain returned an unexpected result."
            case .invalidData: return "The keychain item is missing or invalid."
            case .encodingFailed: return "The keychain item could not be encoded."
            case .decodingFailed: return "The keychain item could not be decoded."
            }
        }
        return error.localizedDescription
    }
}
