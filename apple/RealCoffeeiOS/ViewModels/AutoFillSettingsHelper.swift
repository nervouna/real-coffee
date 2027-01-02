import AuthenticationServices
import Foundation
import Observation
import RealCoffeeKit
import UIKit

@MainActor
@Observable
final class AutoFillSettingsHelper {
    private(set) var isEnabled: Bool = false
    private(set) var hasCheckedStatus: Bool = false
    private(set) var isRefreshing: Bool = false
    private(set) var isRequestingTurnOn: Bool = false
    private(set) var isOpeningSettings: Bool = false
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private var latestRefresh = UUID()
    private let fetchIsEnabled: @Sendable () async -> Bool
    private let requestTurnOn: (@Sendable () async -> Bool)?
    private let openCredentialSettings: @Sendable () async throws -> Void
    private let settingsFallbackURLString: String

    init(
        fetchIsEnabled: @escaping @Sendable () async -> Bool = {
            await SystemCredentialIdentityStore().state().isEnabled
        },
        requestTurnOn: (@Sendable () async -> Bool)? = AutoFillSettingsHelper.defaultRequestTurnOn(),
        openCredentialSettings: @escaping @Sendable () async throws -> Void = {
            try await ASSettingsHelper.openCredentialProviderAppSettings()
        },
        settingsFallbackURLString: String = UIApplication.openSettingsURLString
    ) {
        self.fetchIsEnabled = fetchIsEnabled
        self.requestTurnOn = requestTurnOn
        self.openCredentialSettings = openCredentialSettings
        self.settingsFallbackURLString = settingsFallbackURLString
    }

    var canRequestTurnOn: Bool {
        requestTurnOn != nil && !isEnabled
    }

    func refreshStatus() async {
        await refreshStatus(didEnable: false)
    }

    private func refreshStatus(didEnable: Bool) async {
        let request = UUID()
        latestRefresh = request
        isRefreshing = true
        let enabled = await fetchIsEnabled()
        guard latestRefresh == request else { return }
        isEnabled = enabled || didEnable
        isRefreshing = false
        hasCheckedStatus = true
    }

    @discardableResult
    func requestEnableAutoFill() async -> Bool {
        guard let requestTurnOn else {
            return isEnabled
        }
        isRequestingTurnOn = true
        lastErrorMessage = nil
        defer { isRequestingTurnOn = false }

        let didEnable = await requestTurnOn()
        await refreshStatus(didEnable: didEnable)
        return isEnabled
    }

    func openAutoFillSettings(fallbackOpenURL: @MainActor (URL) -> Void) async {
        isOpeningSettings = true
        lastErrorMessage = nil
        defer { isOpeningSettings = false }

        do {
            try await openCredentialSettings()
        } catch {
            if let fallbackURL = URL(string: settingsFallbackURLString) {
                fallbackOpenURL(fallbackURL)
            } else {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    private static func defaultRequestTurnOn() -> (@Sendable () async -> Bool)? {
        if #available(iOS 18.0, *) {
            return {
                await ASSettingsHelper.requestToTurnOnCredentialProviderExtension()
            }
        }
        return nil
    }
}
