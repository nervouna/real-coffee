import XCTest

final class iOSSettingsNavigationTests: XCTestCase {
    @MainActor
    private func openSettings() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-rcSettingsSyncRetry"]
        app.launch()
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(isPresent(settings, within: 20))
        settings.tap()
        let root = app.navigationBars["Settings"]
        XCTAssertTrue(isPresent(root, within: 10))
        XCTAssertTrue(settings.isSelected)
        return app
    }

    @MainActor
    func testAccountSyncAndAutoFillRetryKeepSeparateFeedback() {
        let app = openSettings()
        assertSummary("Not Enabled", in: app)
        XCTAssertFalse(app.buttons["Sync Vault Now"].exists)
        XCTAssertFalse(app.buttons["Sync AutoFill Passwords"].exists)

        visit("Account", in: app) {
            for text in ["Unlocked", "Email", "Server", "Name", "PBKDF2-SHA256"] {
                XCTAssertTrue(hasText(text, in: app))
            }
            XCTAssertFalse(hasText("Last Sync", in: app))
            XCTAssertFalse(app.buttons["Sync AutoFill Passwords"].exists)
            tap(app.buttons["Sync Vault Now"])
            XCTAssertTrue(isPresent(app.staticTexts["Vault synced."], within: 10))
            XCTAssertTrue(hasText("Last Sync", in: app))
        }

        visit("AutoFill", in: app) {
            let sync = app.buttons["Sync AutoFill Passwords"]
            let enable = app.buttons["Enable AutoFill"]
            XCTAssertFalse(app.buttons["Sync Vault Now"].exists)
            XCTAssertFalse(app.staticTexts["Vault synced."].exists)
            XCTAssertTrue(hasText("Not Enabled", in: app))
            XCTAssertTrue(sync.exists)
            XCTAssertFalse(sync.isEnabled)
            XCTAssertTrue(app.buttons["Open AutoFill Settings"].isHittable)
            tap(enable)
            XCTAssertTrue(enable.waitForNonExistence(timeout: 5))
            XCTAssertTrue(hasText("Enabled", in: app))
            XCTAssertFalse(hasText("Not Enabled", in: app))
            tap(sync)
            let failure = app.staticTexts["AutoFill sync unavailable."]
            XCTAssertTrue(isPresent(failure, within: 5))
            tap(sync)
            XCTAssertTrue(isPresent(app.staticTexts["AutoFill credential store synced."], within: 5))
            XCTAssertFalse(failure.exists)
        }
        assertSummary("Enabled", in: app)
    }

    @MainActor
    func testSecurityVaultAndClipboardControlsAreReachable() {
        let app = openSettings()
        visit("Security", in: app) {
            let faceID = app.switches["Unlock with Face ID"]
            let fallback = app.switches["Allow device passcode fallback"]
            XCTAssertTrue(faceID.exists)
            XCTAssertTrue(fallback.exists)
            XCTAssertEqual(fallback.isEnabled, faceID.value as? String == "1")
            XCTAssertTrue(hasText("Vault lock timeout", in: app))
        }

        visit("Vault", in: app) {
            XCTAssertTrue(app.switches["Hide empty categories"].isHittable)
            XCTAssertTrue(app.switches["Show website icons"].isHittable)
        }

        visit("Clipboard & TOTP", in: app) {
            XCTAssertTrue(hasText("Clear clipboard after", in: app))
            XCTAssertTrue(app.switches["Auto-copy TOTP code"].isHittable)
            XCTAssertTrue(app.buttons["Clear Clipboard Now"].isHittable)
        }
    }

    @MainActor
    func testCancelSignOutThenLockImmediatelyFromSettings() {
        let app = openSettings()
        let settings = app.tabBars.buttons["Settings"]
        let root = app.navigationBars["Settings"]
        let form = app.collectionViews.containing(.button, identifier: "settings.Account").element
        let lock = form.buttons["Lock Vault"]
        let signOut = form.buttons["Sign Out"]
        XCTAssertTrue(lock.isHittable)
        XCTAssertTrue(signOut.isHittable)
        XCTAssertLessThan(lock.frame.maxY, signOut.frame.minY)
        tap(signOut)
        let title = NSPredicate(format: "label == %@", "Sign out of this account?")
        let confirmation = app.descendants(matching: .any).matching(title).firstMatch
        let warning = app.staticTexts["Local encrypted vault data and saved biometric keys on this device will be cleared."]
        XCTAssertTrue(isPresent(confirmation, within: 5))
        XCTAssertTrue(warning.exists)
        let cancel = app.buttons["Cancel"]
        let clock = ProcessInfo.processInfo
        let cancelBy = clock.systemUptime + 5
        XCTAssertTrue(isPresent(cancel, within: cancelBy - clock.systemUptime))
        XCTAssertTrue(satisfies(cancel, \.isEnabled, by: cancelBy))
        XCTAssertTrue(satisfies(cancel, \.isHittable, by: cancelBy))
        cancel.tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertFalse(warning.exists)
        XCTAssertFalse(cancel.exists)
        XCTAssertTrue(root.exists)
        XCTAssertTrue(settings.isSelected)
        let lockBy = clock.systemUptime + 5
        XCTAssertTrue(isPresent(lock, within: lockBy - clock.systemUptime))
        XCTAssertTrue(satisfies(lock, \.isEnabled, by: lockBy))
        XCTAssertTrue(satisfies(lock, \.isHittable, by: lockBy))
        lock.tap()
        XCTAssertTrue(isPresent(app.navigationBars["Locked"], within: 10))
        XCTAssertTrue(app.staticTexts["Vault Locked"].exists)
        XCTAssertFalse(root.exists)
    }

    @MainActor
    private func satisfies(
        _ button: XCUIElement, _ property: KeyPath<XCUIElement, Bool>, by deadline: TimeInterval
    ) -> Bool {
        let clock = ProcessInfo.processInfo
        if button[keyPath: property] { return clock.systemUptime <= deadline }
        let remaining = deadline - clock.systemUptime
        guard remaining > 0 else { return false }
        return button.wait(for: property, toEqual: true, timeout: remaining) && clock.systemUptime <= deadline
    }

    @MainActor
    private func visit(_ title: String, in app: XCUIApplication, check: () -> Void) {
        let link = app.buttons["settings." + title]
        tap(link)
        let bar = app.navigationBars[title]
        XCTAssertTrue(isPresent(bar, within: 10))
        check()
        tap(bar.buttons.firstMatch)
        XCTAssertTrue(isPresent(app.navigationBars["Settings"], within: 10))
    }

    @MainActor
    private func assertSummary(_ status: String, in app: XCUIApplication) {
        let match = NSPredicate(format: "identifier == %@ AND value == %@", "settings.AutoFill", status)
        XCTAssertTrue(isPresent(app.buttons.matching(match).firstMatch, within: 5))
        let summary = app.buttons["settings.AutoFill"]
        XCTAssertEqual(summary.label, "AutoFill")
        XCTAssertEqual(summary.value as? String, status)
    }

    @MainActor
    private func tap(_ button: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(isPresent(button, within: 5), file: file, line: line)
        XCTAssertTrue(button.isEnabled, file: file, line: line)
        XCTAssertTrue(button.isHittable, file: file, line: line)
        button.tap()
    }

    @MainActor
    private func hasText(_ text: String, in app: XCUIApplication) -> Bool {
        let match = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return app.descendants(matching: .any).matching(match).firstMatch.exists
    }
}
