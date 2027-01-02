import XCTest

final class iOSSettingsNavigationTests: XCTestCase {
    @MainActor
    func testSettingsDestinationsSyncRetryAndRootActions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-rcSettingsSyncRetry"]
        app.launch()
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let root = app.navigationBars["Settings"]
        XCTAssertTrue(root.waitForExistence(timeout: 10))
        let summary = app.buttons["settings.AutoFill"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertEqual(summary.value as? String, "Not Enabled")
        XCTAssertFalse(app.buttons["Sync Vault Now"].exists)
        XCTAssertFalse(app.buttons["Sync AutoFill Passwords"].exists)

        visit("Account", in: app) {
            for text in ["Unlocked", "Email", "Server", "Name", "PBKDF2-SHA256"] {
                XCTAssertTrue(hasText(text, in: app))
            }
            XCTAssertFalse(hasText("Last Sync", in: app))
            XCTAssertFalse(app.buttons["Sync AutoFill Passwords"].exists)
            app.buttons["Sync Vault Now"].tap()
            XCTAssertTrue(app.staticTexts["Vault synced."].waitForExistence(timeout: 10))
            XCTAssertTrue(hasText("Last Sync", in: app))
        }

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

        visit("AutoFill", in: app) {
            let sync = app.buttons["Sync AutoFill Passwords"]
            let enable = app.buttons["Enable AutoFill"]
            XCTAssertFalse(app.buttons["Sync Vault Now"].exists)
            XCTAssertFalse(app.staticTexts["Vault synced."].exists)
            XCTAssertTrue(hasText("Not Enabled", in: app))
            XCTAssertTrue(sync.exists)
            XCTAssertFalse(sync.isEnabled)
            XCTAssertTrue(app.buttons["Open AutoFill Settings"].isHittable)
            enable.tap()
            XCTAssertTrue(enable.waitForNonExistence(timeout: 5))
            XCTAssertTrue(sync.isEnabled)
            sync.tap()
            let failure = app.staticTexts["AutoFill sync unavailable."]
            XCTAssertTrue(failure.waitForExistence(timeout: 5))
            XCTAssertTrue(sync.isEnabled)
            sync.tap()
            XCTAssertTrue(app.staticTexts["AutoFill credential store synced."].waitForExistence(timeout: 5))
            XCTAssertFalse(failure.exists)
        }
        XCTAssertEqual(summary.value as? String, "Enabled")

        let lock = app.buttons["Lock Vault"]
        let signOut = app.buttons["Sign Out"]
        XCTAssertTrue(lock.isHittable)
        XCTAssertTrue(signOut.isHittable)
        XCTAssertLessThan(lock.frame.maxY, signOut.frame.minY)
        signOut.tap()
        let confirmation = app.staticTexts["Sign out of this account?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(root.exists)
        XCTAssertTrue(settings.isSelected)
        lock.tap()
        XCTAssertTrue(app.navigationBars["Locked"].waitForExistence(timeout: 10))
        XCTAssertFalse(root.exists)
    }

    @MainActor
    private func visit(_ title: String, in app: XCUIApplication, check: () -> Void) {
        let link = app.buttons["settings." + title]
        XCTAssertTrue(link.isHittable)
        link.tap()
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        check()
        bar.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func hasText(_ text: String, in app: XCUIApplication) -> Bool {
        let match = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return app.descendants(matching: .any).matching(match).firstMatch.exists
    }
}
