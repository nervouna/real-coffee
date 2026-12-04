import Foundation
import LocalAuthentication

public enum BiometricAuthError: Error, Sendable, Equatable {
    case unavailable(String)
    case cancelled
    case userFallback
    case failed(String)
}

public protocol BiometricAuthenticator: Sendable {
    func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool
    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws
}

public struct LocalAuthenticationBiometricAuthenticator: BiometricAuthenticator {
    public let localizedFallbackTitle: String?

    public init(localizedFallbackTitle: String? = nil) {
        self.localizedFallbackTitle = localizedFallbackTitle
    }

    public func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(policy(for: allowDevicePasscodeFallback), error: &error)
    }

    public func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {
        let context = LAContext()
        if let localizedFallbackTitle {
            context.localizedFallbackTitle = localizedFallbackTitle
        }
        let targetPolicy = policy(for: allowDevicePasscodeFallback)

        var preflightError: NSError?
        guard context.canEvaluatePolicy(targetPolicy, error: &preflightError) else {
            throw Self.mapError(preflightError)
        }

        do {
            try await context.evaluatePolicy(targetPolicy, localizedReason: reason)
        } catch {
            throw Self.mapError(error as NSError)
        }
    }

    private func policy(for allowDevicePasscodeFallback: Bool) -> LAPolicy {
        allowDevicePasscodeFallback ? .deviceOwnerAuthentication : .deviceOwnerAuthenticationWithBiometrics
    }

    private static func mapError(_ error: NSError?) -> BiometricAuthError {
        guard let error else {
            return .unavailable("Biometric authentication is unavailable.")
        }
        guard error.domain == LAError.errorDomain else {
            return .failed(error.localizedDescription)
        }
        switch error.code {
        case LAError.userCancel.rawValue,
             LAError.appCancel.rawValue,
             LAError.systemCancel.rawValue:
            return .cancelled
        case LAError.userFallback.rawValue:
            return .userFallback
        case LAError.biometryNotAvailable.rawValue,
             LAError.biometryNotEnrolled.rawValue,
             LAError.passcodeNotSet.rawValue:
            return .unavailable(error.localizedDescription)
        default:
            return .failed(error.localizedDescription)
        }
    }
}
