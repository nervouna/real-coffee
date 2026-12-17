import Foundation
import Observation
import RealCoffeeKit
import SwiftUI

enum VaultLockTimeoutOption: String, CaseIterable, Hashable, Sendable, Identifiable {
    case immediately
    case oneMinute
    case fiveMinutes
    case fifteenMinutes
    case thirtyMinutes
    case oneHour
    case never

    var id: Self { self }

    var title: String {
        switch self {
        case .immediately: return "Immediately"
        case .oneMinute: return "1 minute"
        case .fiveMinutes: return "5 minutes"
        case .fifteenMinutes: return "15 minutes"
        case .thirtyMinutes: return "30 minutes"
        case .oneHour: return "1 hour"
        case .never: return "Never"
        }
    }

    var backgroundTimeoutSeconds: TimeInterval? {
        switch self {
        case .immediately: return 0
        case .oneMinute: return 60
        case .fiveMinutes: return 300
        case .fifteenMinutes: return 900
        case .thirtyMinutes: return 1800
        case .oneHour: return 3600
        case .never: return nil
        }
    }

    var idleTimeoutSeconds: TimeInterval {
        switch self {
        case .immediately, .never: return 0
        case .oneMinute: return 60
        case .fiveMinutes: return 300
        case .fifteenMinutes: return 900
        case .thirtyMinutes: return 1800
        case .oneHour: return 3600
        }
    }

    static func from(idleTimeoutSeconds: TimeInterval) -> VaultLockTimeoutOption {
        if idleTimeoutSeconds <= 0 {
            return .never
        }
        if idleTimeoutSeconds <= 60 {
            return .oneMinute
        }
        if idleTimeoutSeconds <= 300 {
            return .fiveMinutes
        }
        if idleTimeoutSeconds <= 900 {
            return .fifteenMinutes
        }
        if idleTimeoutSeconds <= 1800 {
            return .thirtyMinutes
        }
        return .oneHour
    }
}

@MainActor
protocol PrivacyCovering: AnyObject {
    func show()
    func hide()
}

@MainActor
@Observable
final class iOSAppLifecycleCoordinator {
    private static let timeoutOptionDefaultsKey = "realcoffee.ios.lockTimeoutOption"

    private weak var store: VaultStore?
    private let userDefaults: UserDefaults?
    private let dateProvider: () -> Date
    @ObservationIgnored private let privacyCover: any PrivacyCovering
    @ObservationIgnored private var phaseGeneration = 0
    private(set) var backgroundedAt: Date?
    private(set) var isPrivacyCoverVisible = false
    private(set) var isSceneActive = false
    var lockTimeoutOption: VaultLockTimeoutOption

    init(
        store: VaultStore,
        userDefaults: UserDefaults? = nil,
        dateProvider: @escaping () -> Date = { .now },
        privacyCover: any PrivacyCovering = WindowPrivacyCover()
    ) {
        self.store = store
        self.userDefaults = userDefaults
        self.dateProvider = dateProvider
        self.privacyCover = privacyCover

        if let raw = userDefaults?.string(forKey: Self.timeoutOptionDefaultsKey),
           let saved = VaultLockTimeoutOption(rawValue: raw) {
            self.lockTimeoutOption = saved
            store.idleAutoLockTimeoutSeconds = saved.idleTimeoutSeconds
        } else {
            self.lockTimeoutOption = VaultLockTimeoutOption.from(
                idleTimeoutSeconds: store.idleAutoLockTimeoutSeconds
            )
        }
    }

    func setLockTimeout(_ option: VaultLockTimeoutOption) {
        lockTimeoutOption = option
        userDefaults?.set(option.rawValue, forKey: Self.timeoutOptionDefaultsKey)
        store?.idleAutoLockTimeoutSeconds = option.idleTimeoutSeconds
    }

    func recordUserActivity() {
        store?.recordUserActivity()
    }

    func handleScenePhaseChange(_ phase: ScenePhase, authViewModel: AuthViewModel) async {
        guard let store else {
            return
        }

        phaseGeneration &+= 1
        let generation = phaseGeneration
        isSceneActive = phase == .active

        switch phase {
        case .background:
            showPrivacyCover()
            if store.status == .unlocked {
                if lockTimeoutOption == .immediately {
                    try? await store.lock()
                    authViewModel.resetLockPresentationState()
                    backgroundedAt = nil
                } else if lockTimeoutOption.backgroundTimeoutSeconds != nil {
                    backgroundedAt = dateProvider()
                }
            } else if store.status == .locked {
                authViewModel.resetLockPresentationState()
            }

        case .inactive:
            showPrivacyCover()

        case .active:
            if store.status == .unlocked,
               let bgAt = backgroundedAt,
               let timeout = lockTimeoutOption.backgroundTimeoutSeconds,
               dateProvider().timeIntervalSince(bgAt) >= timeout {
                try? await store.lock()
                authViewModel.resetLockPresentationState()
            }
            backgroundedAt = nil

            if store.status == .unlocked {
                store.recordUserActivity()
            } else if store.status == .locked {
                await triggerAutoBiometricUnlockIfActive(authViewModel: authViewModel)
            }

            store.appDidBecomeActive()

            if generation == phaseGeneration {
                hidePrivacyCover()
            }

        @unknown default:
            showPrivacyCover()
        }
    }

    func handleInitialScenePhase(_ phase: ScenePhase, authViewModel: AuthViewModel) async {
        guard phaseGeneration == 0 else {
            return
        }
        isSceneActive = phase == .active
        await triggerAutoBiometricUnlockIfActive(authViewModel: authViewModel)
    }

    func triggerAutoBiometricUnlockIfActive(authViewModel: AuthViewModel) async {
        guard isSceneActive, let store, store.status == .locked else {
            return
        }
        await authViewModel.triggerAutoBiometricUnlockIfNeeded(store: store)
    }

    private func showPrivacyCover() {
        isPrivacyCoverVisible = true
        privacyCover.show()
    }

    private func hidePrivacyCover() {
        isPrivacyCoverVisible = false
        privacyCover.hide()
    }
}
