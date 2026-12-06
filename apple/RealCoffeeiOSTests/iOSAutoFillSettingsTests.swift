import Foundation
import Testing
import UIKit
@testable import RealCoffeeiOS

private final class MockAutoFillSettingsBox: @unchecked Sendable {
    var isEnabled = false
    var fetchCount = 0
    var requestTurnOnCount = 0
    var nextTurnOnResult = false
    var openCredentialSettingsCount = 0
    var shouldThrowOnOpenCredentialSettings = false
}

private enum MockSettingsError: Error {
    case unavailable
}

@Suite
struct iOSAutoFillSettingsTests {
    @Test
    @MainActor
    func statusRefreshReflectsEnabledAndDisabledStates() async {
        let box = MockAutoFillSettingsBox()
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: { box.fetchCount += 1; return box.isEnabled },
            requestTurnOn: nil,
            openCredentialSettings: {}
        )

        #expect(!helper.hasCheckedStatus)
        #expect(!helper.isEnabled)

        await helper.refreshStatus()
        #expect(helper.hasCheckedStatus)
        #expect(!helper.isEnabled)
        #expect(box.fetchCount == 2)

        box.isEnabled = true
        await helper.refreshStatus()
        #expect(helper.isEnabled)
        #expect(box.fetchCount == 2)

        box.isEnabled = false
        await helper.refreshStatus()
        #expect(!helper.isEnabled)
        #expect(box.fetchCount == 3)
    }

    @Test
    @MainActor
    func requestTurnOnUpdatesEnabledStatusOnIOS18Flow() async {
        let box = MockAutoFillSettingsBox()
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: {
                box.fetchCount += 1
                return box.isEnabled
            },
            requestTurnOn: {
                box.requestTurnOnCount += 1
                if box.nextTurnOnResult {
                    box.isEnabled = true
                }
                return box.nextTurnOnResult
            },
            openCredentialSettings: {}
        )

        #expect(helper.canRequestTurnOn)

        box.nextTurnOnResult = false
        let declinedResult = await helper.requestEnableAutoFill()
        #expect(!declinedResult)
        #expect(!helper.isEnabled)
        #expect(box.requestTurnOnCount == 1)
        #expect(box.fetchCount == 1)
        #expect(helper.canRequestTurnOn)

        box.nextTurnOnResult = true
        let acceptedResult = await helper.requestEnableAutoFill()
        #expect(acceptedResult)
        #expect(helper.isEnabled)
        #expect(box.requestTurnOnCount == 2)
        #expect(box.fetchCount == 2)
        #expect(!helper.canRequestTurnOn)
    }

    @Test
    @MainActor
    func unavailableTurnOnFlowDisablesInAppPrompt() async {
        let box = MockAutoFillSettingsBox()
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: {
                box.fetchCount += 1
                return box.isEnabled
            },
            requestTurnOn: nil,
            openCredentialSettings: {}
        )

        #expect(!helper.canRequestTurnOn)
        let result = await helper.requestEnableAutoFill()
        #expect(!result)
        #expect(box.fetchCount == 0)
    }

    @Test
    @MainActor
    func openAutoFillSettingsUsesCredentialProviderSettingsAndFallsBackToAppSettings() async {
        let box = MockAutoFillSettingsBox()
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: { box.isEnabled },
            requestTurnOn: nil,
            openCredentialSettings: {
                box.openCredentialSettingsCount += 1
                if box.shouldThrowOnOpenCredentialSettings {
                    throw MockSettingsError.unavailable
                }
            }
        )

        var openedFallbackURLs: [URL] = []

        await helper.openAutoFillSettings { url in
            openedFallbackURLs.append(url)
        }
        #expect(box.openCredentialSettingsCount == 1)
        #expect(openedFallbackURLs.isEmpty)
        #expect(helper.lastErrorMessage == nil)

        box.shouldThrowOnOpenCredentialSettings = true
        await helper.openAutoFillSettings { url in
            openedFallbackURLs.append(url)
        }
        #expect(box.openCredentialSettingsCount == 2)
        #expect(openedFallbackURLs == [URL(string: UIApplication.openSettingsURLString)!])
        #expect(helper.lastErrorMessage == nil)
    }
}
