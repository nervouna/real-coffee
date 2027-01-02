import XCTest

final class iOSWebsiteIconSettingsTests: XCTestCase {
    @MainActor
    func testWebsiteIconSwitchPersistsAcrossVaultTabs() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()
        let control = iconSetting(in: app)
        let initial = try XCTUnwrap(control.value as? String)
        XCTAssertTrue(["0", "1"].contains(initial))
        let changed = initial == "1" ? "0" : "1"
        let offset = CGVector(dx: 0.9, dy: 0.5)
        control.coordinate(withNormalizedOffset: offset).tap()
        XCTAssertEqual(control.value as? String, changed)
        app.navigationBars["Vault"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Vault"].tap()
        XCTAssertTrue(app.navigationBars["Vault"].waitForExistence(timeout: 10))
        let returned = iconSetting(in: app)
        XCTAssertEqual(returned.value as? String, changed)
        returned.coordinate(withNormalizedOffset: offset).tap()
        XCTAssertEqual(returned.value as? String, initial)
    }

    @MainActor
    private func iconSetting(in app: XCUIApplication) -> XCUIElement {
        let tab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        app.buttons["settings.Vault"].tap()
        XCTAssertTrue(app.navigationBars["Vault"].waitForExistence(timeout: 10))
        let control = app.switches["Show website icons"]
        if !control.exists || !control.isHittable || control.frame.maxY > tab.frame.minY {
            app.collectionViews.firstMatch.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(control.waitForExistence(timeout: 5))
        XCTAssertTrue(control.isHittable)
        return control
    }
}
