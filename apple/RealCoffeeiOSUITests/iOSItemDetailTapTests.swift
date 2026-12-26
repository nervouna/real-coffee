import XCTest

final class iOSItemDetailTapTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()
    }

    private func openItem(_ name: String) {
        let row = app.cells.containing(.staticText, identifier: name).element
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(row.isHittable)
        row.tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTappingAUsernameRowCopiesItAndShowsTheBanner() {
        openItem("Fixture Login")
        let username = app.buttons["Username"]
        XCTAssertTrue(username.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Username copied"].exists)
        username.tap()
        XCTAssertTrue(app.staticTexts["Username copied"].waitForExistence(timeout: 5))
    }

    func testTappingTheEyeRevealsThePasswordWithoutCopying() {
        openItem("Fixture Login")
        let reveal = app.buttons["Reveal"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 10))
        reveal.tap()
        XCTAssertTrue(app.staticTexts["Str0ng!Pass#99"].waitForExistence(timeout: 5))
        let banner = app.staticTexts["Password copied"]
        XCTAssertFalse(banner.waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["Hide"].exists)
    }

    func testEditToolbarButtonOpensTheEditor() {
        openItem("Fixture Login")
        let edit = app.navigationBars["Fixture Login"].buttons["Edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        edit.tap()
        XCTAssertTrue(app.navigationBars["Edit Item"].waitForExistence(timeout: 10))
    }

    func testToolbarShowsTwoIconsForFavoriteOffAndOn() {
        openItem("Fixture Login")
        let bar = app.navigationBars["Fixture Login"]
        let add = bar.buttons["Add to Favorites"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        XCTAssertTrue(bar.buttons["Edit"].exists)
        XCTAssertEqual(bar.staticTexts.matching(identifier: "Edit").count, 0)
        attachScreenshot("toolbar-favorite-off")
        add.tap()
        XCTAssertTrue(bar.buttons["Remove from Favorites"].waitForExistence(timeout: 10))
        attachScreenshot("toolbar-favorite-on")
    }

    func testLoginScreenshot() {
        openItem("Fixture Login")
        XCTAssertTrue(app.buttons["Website"].firstMatch.waitForExistence(timeout: 10))
        attachScreenshot("login")
    }

    func testCardScreenshot() {
        openItem("Fixture Card")
        XCTAssertTrue(app.buttons["Number"].waitForExistence(timeout: 10))
        attachScreenshot("card")
    }

    func testCardNumberIsGroupedAndBrandIsABadgeOnTheNumberRow() {
        openItem("Fixture Card")
        let number = app.buttons["Number"]
        XCTAssertTrue(number.waitForExistence(timeout: 10))
        let badge = app.staticTexts["card-brand-badge"]
        XCTAssertTrue(badge.exists)
        XCTAssertEqual(badge.label, "Visa")
        XCTAssertFalse(app.buttons["Brand"].exists)
        XCTAssertFalse(app.staticTexts["Brand"].exists)
        XCTAssertGreaterThan(badge.frame.minX, number.frame.midX)
        attachScreenshot("card-number-hidden")
        XCTAssertFalse(app.staticTexts["4111 1111 1111 4242"].exists)
        app.buttons["Reveal"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["4111 1111 1111 4242"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["4111111111114242"].exists)
        XCTAssertEqual(badge.label, "Visa")
        attachScreenshot("card-number-revealed")
    }

    func testCardWithoutANumberShowsItsBrandRow() {
        openItem("Fixture Numberless Card")
        let brand = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'Brand' AND label CONTAINS 'Mastercard'")
        ).firstMatch
        XCTAssertTrue(brand.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Number"].exists)
        XCTAssertFalse(app.staticTexts["Number"].exists)
        XCTAssertFalse(app.staticTexts["card-brand-badge"].exists)
        attachScreenshot("card-without-number-brand-row")
    }

    func testTappingTheNumberRowShowsTheCopiedBanner() {
        openItem("Fixture Card")
        let number = app.buttons["Number"]
        XCTAssertTrue(number.waitForExistence(timeout: 10))
        number.tap()
        XCTAssertTrue(app.staticTexts["Card Number copied"].waitForExistence(timeout: 5))
    }

    func testSecureNoteScreenshot() {
        openItem("Fixture Note")
        XCTAssertTrue(app.staticTexts["Secure Note"].waitForExistence(timeout: 10))
        attachScreenshot("note")
    }

    func testLoginStatesNameAndTypeOnce() {
        openItem("Fixture Login")
        assertNameAndTypeOnce(name: "Fixture Login", type: "Login")
    }

    func testCardStatesNameAndTypeOnce() {
        openItem("Fixture Card")
        XCTAssertTrue(app.buttons["Number"].waitForExistence(timeout: 10))
        assertNameAndTypeOnce(name: "Fixture Card", type: "Card")
    }

    func testSecureNoteStatesNameAndTypeOnce() {
        openItem("Fixture Note")
        assertNameAndTypeOnce(name: "Fixture Note", type: "Secure Note")
    }

    func testLoginShowsNoDetailsSection() {
        openItem("Fixture Login")
        assertNoDetailsSection(type: "Login")
    }

    func testCardShowsNoDetailsSection() {
        openItem("Fixture Card")
        assertNoDetailsSection(type: "Card")
    }

    func testSecureNoteShowsNoDetailsSection() {
        openItem("Fixture Note")
        assertNoDetailsSection(type: "Secure Note")
    }

    func testLoginWithDatesShowsUpdatedAndCreatedFootnote() {
        openItem("Fixture Login")
        let updated = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Updated'")).firstMatch
        let created = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Created'")).firstMatch
        for _ in 0..<5 where !updated.exists || !created.exists {
            app.swipeUp()
        }
        XCTAssertTrue(updated.waitForExistence(timeout: 10))
        XCTAssertTrue(created.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Details"].exists)
        XCTAssertFalse(app.otherElements["Details"].exists)
        attachScreenshot("login-dates")
    }

    func testCardWithoutDatesShowsNoFootnote() {
        openItem("Fixture Card")
        XCTAssertTrue(app.buttons["Number"].waitForExistence(timeout: 10))
        app.swipeUp()
        XCTAssertFalse(app.staticTexts["Details"].exists)
        XCTAssertFalse(app.otherElements["Details"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Updated'")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Created'")).firstMatch.exists)
    }

    private func assertNoDetailsSection(type: String) {
        XCTAssertTrue(app.staticTexts[type].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Details"].exists)
        XCTAssertFalse(app.otherElements["Details"].exists)
    }

    private func assertNameAndTypeOnce(name: String, type: String) {
        XCTAssertTrue(app.staticTexts[type].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: name).count, 1)
        XCTAssertEqual(app.staticTexts.matching(identifier: type).count, 1)
    }
}
