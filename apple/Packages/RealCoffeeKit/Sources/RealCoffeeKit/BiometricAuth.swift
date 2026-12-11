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

    static func evaluateBiometricsOnly(_ context: LAContext, reason: String) throws {
        let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
        var preflightError: NSError?
        guard context.canEvaluatePolicy(policy, error: &preflightError) else {
            throw mapError(preflightError)
        }
        let outcome = BiometricEvaluationOutcome()
        context.evaluatePolicy(policy, localizedReason: reason) { success, error in
            outcome.finish(success ? nil : mapError((error as NSError?) ?? Self.unknownFailure))
        }
        if let failure = outcome.wait() {
            throw failure
        }
    }

    private static var unknownFailure: NSError {
        NSError(domain: LAError.errorDomain, code: LAError.authenticationFailed.rawValue)
    }

    private func policy(for allowDevicePasscodeFallback: Bool) -> LAPolicy {
        allowDevicePasscodeFallback ? .deviceOwnerAuthentication : .deviceOwnerAuthenticationWithBiometrics
    }

    static func mapError(_ error: NSError?) -> BiometricAuthError {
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

private final class BiometricEvaluationOutcome: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var failure: BiometricAuthError?

    func finish(_ failure: BiometricAuthError?) {
        lock.withLock { self.failure = failure }
        semaphore.signal()
    }

    func wait() -> BiometricAuthError? {
        semaphore.wait()
        return lock.withLock { failure }
    }
}
