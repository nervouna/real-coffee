import XCTest

private func isPresent(_ element: XCUIElement, within timeout: TimeInterval) -> Bool {
    let clock = ProcessInfo.processInfo
    let deadline = clock.systemUptime + timeout
    if element.exists { return clock.systemUptime <= deadline }
    let remaining = deadline - clock.systemUptime
    return remaining > 0 && element.waitForExistence(timeout: remaining) && clock.systemUptime <= deadline
}

func boundVaultRow(
    named name: String, in app: XCUIApplication
) -> (cell: XCUIElement, frame: CGRect, titleFrame: CGRect)? {
    let rows = app.cells.containing(.staticText, identifier: name)
    XCTAssertTrue(isPresent(rows.element, within: 20))
    let cells = rows.allElementsBoundByAccessibilityElement
    guard cells.count == 1, let cell = cells.first else {
        XCTFail("Expected one vault cell")
        return nil
    }
    let titles = cell.staticTexts.matching(identifier: name).allElementsBoundByAccessibilityElement
    guard titles.count == 1, let title = titles.first else {
        XCTFail("Expected one title in the vault cell")
        return nil
    }
    let frame = cell.frame
    let titleFrame = title.frame
    guard !frame.isEmpty, !titleFrame.isEmpty, app.frame.contains(frame), frame.contains(titleFrame) else {
        XCTFail("Vault cell or title is outside its container")
        return nil
    }
    XCTAssertTrue(cell.isHittable)
    XCTAssertTrue(title.isHittable)
    guard cell.exists, cell.isEnabled, title.exists, title.isEnabled, title.label == name,
          cell.frame == frame, title.frame == titleFrame else {
        XCTFail("Vault cell or title changed before input")
        return nil
    }
    return (cell, frame, titleFrame)
}

final class iOSItemDetailTapTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
    }

    private func openItem(_ name: String, fixture: String? = nil) {
        if let fixture {
            app.launchArguments.append("-rcDetail-\(fixture)")
        }
        app.launch()
        selectItem(name)
    }

    private func selectItem(_ name: String) {
        guard let row = boundVaultRow(named: name, in: app) else { return }
        let offset = CGVector(
            dx: (row.titleFrame.midX - row.frame.minX) / row.frame.width,
            dy: (row.titleFrame.midY - row.frame.minY) / row.frame.height
        )
        let target = row.cell.coordinate(withNormalizedOffset: offset)
        let point = target.screenPoint
        XCTAssertTrue(row.frame.contains(point) && row.titleFrame.contains(point))
        target.tap()
        XCTAssertTrue(isPresent(app.navigationBars[name], within: 10))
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
        XCTAssertTrue(isPresent(username, within: 10))
        XCTAssertFalse(app.staticTexts["Username copied"].exists)
        username.tap()
        XCTAssertTrue(app.staticTexts["Username copied"].waitForExistence(timeout: 5))
    }

    func testTappingTheEyeRevealsThePasswordWithoutCopying() {
        openItem("Fixture Login")
        let reveal = app.buttons["Reveal"]
        XCTAssertTrue(isPresent(reveal, within: 10))
        reveal.tap()
        XCTAssertTrue(app.staticTexts["Str0ng!Pass#99"].waitForExistence(timeout: 5))
        let banner = app.staticTexts["Password copied"]
        XCTAssertFalse(banner.waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["Hide"].exists)
    }

    func testEditToolbarButtonOpensTheEditor() {
        openItem("Fixture Login")
        let edit = app.navigationBars["Fixture Login"].buttons["Edit"]
        XCTAssertTrue(isPresent(edit, within: 10))
        edit.tap()
        XCTAssertTrue(app.navigationBars["Edit Item"].waitForExistence(timeout: 10))
    }

    func testToolbarShowsTwoIconsForFavoriteOffAndOn() {
        openItem("Fixture Login")
        let bar = app.navigationBars["Fixture Login"]
        let add = bar.buttons["Add to Favorites"]
        XCTAssertTrue(isPresent(add, within: 10))
        XCTAssertTrue(bar.buttons["Edit"].exists)
        XCTAssertEqual(bar.staticTexts.matching(identifier: "Edit").count, 0)
        attachScreenshot("toolbar-favorite-off")
        add.tap()
        XCTAssertTrue(bar.buttons["Remove from Favorites"].waitForExistence(timeout: 10))
        attachScreenshot("toolbar-favorite-on")
    }

    func testLoginScreenshot() {
        openItem("Fixture Login")
        XCTAssertTrue(isPresent(app.buttons["Website"].firstMatch, within: 10))
        attachScreenshot("login")
    }

    func testCardScreenshot() {
        openItem("Fixture Card")
        XCTAssertTrue(isPresent(app.buttons["Number"], within: 10))
        attachScreenshot("card")
    }

    private func gestureTarget(_ buttons: [XCUIElement]) -> XCUIElement? {
        guard let button = buttons.first else {
            XCTFail("Missing gesture target")
            return nil
        }
        guard buttons.count == 1 else {
            XCTFail("Ambiguous gesture target")
            return nil
        }
        guard button.exists, button.isEnabled, button.isHittable else {
            XCTFail("Gesture target is unavailable")
            return nil
        }
        let frame = button.frame
        guard !frame.isEmpty, app.frame.contains(frame) else {
            XCTFail("Gesture target is outside the app")
            return nil
        }
        return button
    }

    @MainActor
    func testCardNumberIsGroupedAndKeepsItsNetworkMarkWhenRevealed() throws {
        openItem("Fixture Card")
        try checkCardMark("Visa", width: app.frame.width)
    }

    @MainActor
    func testNarrowCardKeepsTheStoredNetworkAtAccessibilitySizeInDarkMode() throws {
        openItem("Fixture Card", fixture: "card-narrow")
        try checkCardMark("UnionPay", width: 320)
    }

    @MainActor
    private func checkCardMark(_ expected: String, width: CGFloat) throws {
        let number = app.buttons["Number"]
        XCTAssertTrue(isPresent(number, within: 10))
        let mark = app.images["card-network-mark"]
        XCTAssertTrue(mark.exists)
        XCTAssertEqual(mark.label, expected)
        XCTAssertFalse(app.staticTexts["card-brand-badge"].exists)
        XCTAssertFalse(app.buttons["Brand"].exists)
        XCTAssertFalse(app.staticTexts["Brand"].exists)
        let grouped = "4111 1111 1111 4242"
        XCTAssertTrue(number.value as? String == "hidden")
        XCTAssertFalse(try hasStaticText(grouped))
        let numberFrame = number.frame
        let markFrame = mark.frame
        let top = max(numberFrame.minY, markFrame.minY)
        let bottom = min(numberFrame.maxY, markFrame.maxY)
        let buttons = app.buttons.matching(identifier: "Reveal").allElementsBoundByAccessibilityElement
        let rowButtons = buttons.filter { button in
            let frame = button.frame
            return frame.minX >= markFrame.maxX && frame.midY > top && frame.midY < bottom
        }
        guard let reveal = gestureTarget(rowButtons) else { return }
        func checkGeometry(_ eye: XCUIElement) {
            let field = number.frame
            let logo = mark.frame
            XCTAssertTrue(app.frame.contains(field) && app.frame.contains(logo) && app.frame.contains(eye.frame))
            XCTAssertEqual(field.minX, app.frame.midX - width / 2 + 35, accuracy: 1)
            XCTAssertGreaterThanOrEqual(field.height, 44)
            XCTAssertGreaterThanOrEqual(field.width, 150)
            XCTAssertGreaterThanOrEqual(logo.minX, field.maxX)
            XCTAssertEqual(logo.midY, field.midY, accuracy: 1)
            XCTAssertEqual(logo.width, 45, accuracy: 1)
            XCTAssertEqual(logo.height, 30, accuracy: 1)
            XCTAssertGreaterThanOrEqual(eye.frame.minX, logo.maxX)
            XCTAssertEqual(eye.frame.midY, field.midY, accuracy: 1)
            XCTAssertEqual(eye.frame.maxX, app.frame.midX + width / 2 - 35, accuracy: 1)
            XCTAssertGreaterThanOrEqual(eye.frame.width, 44)
            XCTAssertGreaterThanOrEqual(eye.frame.height, 44)
            XCTAssertTrue(eye.isHittable && number.isHittable)
        }
        checkGeometry(reveal)
        reveal.tap()
        let hide = app.buttons["Hide"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        XCTAssertTrue(number.value as? String == grouped)
        XCTAssertTrue(try hasStaticText(grouped))
        XCTAssertFalse(try hasStaticText("4111111111114242"))
        XCTAssertEqual(mark.label, expected)
        checkGeometry(hide)
        if width == 320 {
            XCTAssertGreaterThan(number.frame.height, 100)
        }
        hide.tap()
        XCTAssertTrue(number.value as? String == "hidden")
    }

    @MainActor
    private func hasStaticText(_ value: String) throws -> Bool {
        var pending = [try app.snapshot()]
        while let item = pending.popLast() {
            if item.elementType == .staticText && item.label == value { return true }
            pending.append(contentsOf: item.children)
        }
        return false
    }

    func testUnknownStoredBrandKeepsItsNameWithoutInferringFromTheNumber() {
        openItem("Fixture Card", fixture: "card-unknown")
        let brand = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'Brand' AND label CONTAINS 'Local Visa Alternative'")
        ).element
        XCTAssertTrue(isPresent(brand, within: 10))
        let number = app.buttons["Number"]
        XCTAssertTrue(number.isHittable)
        XCTAssertTrue(number.value as? String == "hidden")
        XCTAssertLessThanOrEqual(number.frame.maxY, brand.frame.minY)
        XCTAssertFalse(app.images["card-network-mark"].exists)
    }

    func testRepromptProtectsTheCardMarkAndNumberActions() {
        openItem("Fixture Card", fixture: "card-gated")
        XCTAssertTrue(isPresent(app.secureTextFields["Master Password"], within: 10))
        XCTAssertFalse(app.buttons["Number"].exists)
        XCTAssertFalse(app.images["card-network-mark"].exists)
        XCTAssertFalse(app.buttons["Reveal"].exists)
        XCTAssertFalse(app.buttons["Edit"].exists)
    }

    func testCardWithoutANumberShowsItsBrandRow() {
        openItem("Fixture Numberless Card")
        let brand = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'Brand' AND label CONTAINS 'Mastercard'")
        ).firstMatch
        XCTAssertTrue(isPresent(brand, within: 10))
        XCTAssertFalse(app.buttons["Number"].exists)
        XCTAssertFalse(app.staticTexts["Number"].exists)
        XCTAssertFalse(app.staticTexts["card-brand-badge"].exists)
        XCTAssertFalse(app.images["card-network-mark"].exists)
        attachScreenshot("card-without-number-brand-row")
    }

    func testTappingTheNumberRowShowsTheCopiedBanner() {
        openItem("Fixture Card")
        let number = app.buttons["Number"]
        XCTAssertTrue(isPresent(number, within: 10))
        number.tap()
        XCTAssertTrue(app.staticTexts["Card Number copied"].waitForExistence(timeout: 5))
        XCTAssertTrue(number.value as? String == "hidden")
        guard let target = gestureTarget(app.buttons.matching(identifier: "Number").allElementsBoundByAccessibilityElement)
        else { return }
        target.press(forDuration: 1)
        let show = app.buttons["Show in Large Type"]
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Copy"].exists)
        show.tap()
        let largeType = app.navigationBars["Number"]
        XCTAssertTrue(largeType.waitForExistence(timeout: 5))
        largeType.buttons["Done"].tap()
        XCTAssertTrue(number.waitForExistence(timeout: 5))
        XCTAssertTrue(number.value as? String == "hidden")
        XCTAssertTrue(app.images["card-network-mark"].exists)
    }

    func testSecureNoteScreenshot() {
        openItem("Fixture Note")
        XCTAssertTrue(isPresent(app.staticTexts["Secure Note"], within: 10))
        attachScreenshot("note")
    }

    func testLoginStatesNameAndTypeOnce() {
        openItem("Fixture Login")
        assertNameAndTypeOnce(name: "Fixture Login", type: "Login")
    }

    func testCardStatesNameAndTypeOnce() {
        openItem("Fixture Card")
        XCTAssertTrue(isPresent(app.buttons["Number"], within: 10))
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
        XCTAssertTrue(isPresent(updated, within: 10))
        XCTAssertTrue(isPresent(created, within: 10))
        XCTAssertFalse(app.staticTexts["Details"].exists)
        XCTAssertFalse(app.otherElements["Details"].exists)
        attachScreenshot("login-dates")
    }

    func testCardWithoutDatesShowsNoFootnote() {
        openItem("Fixture Card")
        XCTAssertTrue(isPresent(app.buttons["Number"], within: 10))
        app.swipeUp()
        XCTAssertFalse(app.staticTexts["Details"].exists)
        XCTAssertFalse(app.otherElements["Details"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Updated'")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Created'")).firstMatch.exists)
    }

    private func assertNoDetailsSection(type: String) {
        XCTAssertTrue(isPresent(app.staticTexts[type], within: 10))
        XCTAssertFalse(app.staticTexts["Details"].exists)
        XCTAssertFalse(app.otherElements["Details"].exists)
    }

    private func assertNameAndTypeOnce(name: String, type: String) {
        XCTAssertTrue(isPresent(app.staticTexts[type], within: 10))
        XCTAssertGreaterThan(app.staticTexts.matching(identifier: name).count, 0)
        XCTAssertEqual(app.navigationBars[name].staticTexts.matching(identifier: name).count, 0)
        XCTAssertEqual(app.staticTexts.matching(identifier: name).count, 1)
        XCTAssertTrue(app.staticTexts[name].isHittable)
        XCTAssertEqual(app.staticTexts.matching(identifier: type).count, 1)
    }
}

extension iOSItemDetailTapTests {
    private func date(_ prefix: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    private func assertNoExtraRows() {
        XCTAssertFalse(app.cells.containing(.staticText, identifier: "Login").firstMatch.exists)
        for heading in ["Credentials", "Details", "Websites"] {
            XCTAssertFalse(app.staticTexts[heading].exists)
            XCTAssertFalse(app.otherElements[heading].exists)
        }
        XCTAssertFalse(app.buttons["Move to Trash"].exists)
        XCTAssertFalse(app.buttons["Copy"].exists)
        XCTAssertFalse(app.buttons["Open"].exists)
    }

    private func assertSignInFields() -> CGRect {
        let bar = app.navigationBars["Northwind"]
        let username = app.buttons["Username"]
        let password = app.buttons["Password"]
        let reveal = app.buttons["Reveal"]
        XCTAssertTrue(isPresent(username, within: 10))
        assertNameAndTypeOnce(name: "Northwind", type: "Login")
        XCTAssertFalse(bar.staticTexts["Northwind"].exists)
        XCTAssertTrue(app.staticTexts["Personal"].exists)
        XCTAssertLessThan(bar.buttons["Add to Favorites"].frame.midX, bar.buttons["Edit"].frame.midX)
        XCTAssertLessThan(bar.buttons["Edit"].frame.midX, bar.buttons["More"].frame.midX)
        XCTAssertEqual(username.value as? String, "avery.chen")
        XCTAssertEqual(password.value as? String, "hidden")
        XCTAssertFalse(app.staticTexts["vK9#mQ2$xL7!pR4&wZ8^nB3*"].exists)
        XCTAssertTrue(reveal.isHittable)
        XCTAssertGreaterThanOrEqual(reveal.frame.width, 44)
        XCTAssertGreaterThanOrEqual(reveal.frame.height, 44)
        XCTAssertGreaterThanOrEqual(reveal.frame.minX, password.frame.maxX)
        XCTAssertLessThanOrEqual(reveal.frame.maxX, app.frame.maxX - 16)
        XCTAssertEqual(username.frame.minX, 35, accuracy: 2)
        XCTAssertEqual(password.frame.minX, username.frame.minX, accuracy: 1)
        XCTAssertEqual(password.frame.midY - username.frame.midY, 66, accuracy: 3)
        assertNoExtraRows()
        return username.frame
    }

    func testPopulatedAndMinimalLoginsKeepTheSameHeadingAndInitialFields() {
        openItem("Northwind", fixture: "populated")
        let first = assertSignInFields()
        let code = app.buttons["Verification Code"]
        XCTAssertTrue(code.isHittable)
        let spoken = code.value as? String
        XCTAssertNotNil(spoken?.range(of: #"^\d{3} \d{3}, ([1-9]|[12]\d|30) seconds? remaining$"#, options: .regularExpression))
        let website = app.buttons["Website"]
        XCTAssertEqual(website.value as? String, "https://northwind.example")
        XCTAssertEqual(code.frame.midY - app.buttons["Password"].frame.midY, 66, accuracy: 4)
        XCTAssertEqual(website.frame.midY - code.frame.midY, 82, accuracy: 4)
        let updated = date("Updated ")
        let created = date("Created ")
        XCTAssertEqual(website.frame.minX, first.minX, accuracy: 1)
        XCTAssertEqual(updated.frame.minX, first.minX, accuracy: 1)
        XCTAssertEqual(created.frame.minX, first.minX, accuracy: 1)
        XCTAssertEqual(updated.frame.minY - website.frame.maxY, 21, accuracy: 3)
        XCTAssertGreaterThan(created.frame.minY, updated.frame.minY)
        XCTAssertFalse(date("Created and updated ").exists)

        app.terminate()
        app.launchArguments = ["-rcUITestFixture"]
        openItem("Northwind", fixture: "minimal")
        let second = assertSignInFields()
        XCTAssertEqual(first.minY, second.minY, accuracy: 1)
        XCTAssertEqual(first.minX, second.minX, accuracy: 1)
        XCTAssertFalse(app.buttons["Verification Code"].exists)
        XCTAssertFalse(app.buttons["Website"].exists)
        XCTAssertFalse(app.buttons["Notes"].exists)
        XCTAssertFalse(date("Updated ").exists)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Created '")).count, 1)
        let combined = date("Created and updated ")
        XCTAssertTrue(combined.exists)
        XCTAssertEqual(combined.frame.minX, second.minX, accuracy: 1)
        XCTAssertEqual(combined.frame.minY - app.buttons["Password"].frame.maxY, 21, accuracy: 3)
    }

    func testLongHeadingAndNotesScrollWithoutEmptySignInOrWebsiteRows() {
        let name = "Northwind design and engineering shared services in Singapore"
        openItem(name, fixture: "long")
        assertNameAndTypeOnce(name: name, type: "Login")
        let heading = app.staticTexts[name]
        XCTAssertGreaterThan(heading.frame.height, 40)
        XCTAssertEqual(heading.frame.minX, app.frame.minX + 16 + 52 + 12, accuracy: 1)
        XCTAssertLessThanOrEqual(heading.frame.maxX, app.frame.maxX - 16)
        XCTAssertFalse(app.staticTexts["Personal"].exists)
        XCTAssertFalse(app.buttons["Username"].exists)
        XCTAssertFalse(app.buttons["Password"].exists)
        XCTAssertFalse(app.buttons["Verification Code"].exists)
        assertNoExtraRows()
        let websites = app.buttons.matching(identifier: "Website")
        XCTAssertEqual(websites.count, 2)
        let first = websites.element(boundBy: 0)
        let second = websites.element(boundBy: 1)
        XCTAssertEqual(first.value as? String, "https://northwind.example")
        XCTAssertEqual(second.value as? String, "ssh://build.example.com")
        XCTAssertEqual(first.frame.minY - app.staticTexts["Login"].frame.maxY, 27, accuracy: 5)
        XCTAssertEqual(second.frame.midY - first.frame.midY, 66, accuracy: 3)
        XCTAssertTrue(second.isHittable)
        second.tap()
        XCTAssertTrue(app.staticTexts["URL copied"].waitForExistence(timeout: 5))
        let notes = app.buttons["Notes"]
        XCTAssertEqual(notes.frame.minX, first.frame.minX, accuracy: 1)
        XCTAssertGreaterThan(notes.frame.minY, second.frame.maxY)
        XCTAssertFalse(app.navigationBars[name].staticTexts[name].exists)
        app.swipeUp()
        XCTAssertTrue(app.navigationBars[name].staticTexts[name].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: name).count, 1)
        let footer = date("Created and updated ")
        for _ in 0..<6 where !footer.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(footer.isHittable)
        XCTAssertEqual(footer.frame.minX, notes.frame.minX, accuracy: 1)
        XCTAssertEqual(footer.frame.minY - notes.frame.maxY, 21, accuracy: 3)
    }

    func testPasswordTapAndLongPressKeepTheValueMaskedOutsideLargeType() {
        openItem("Fixture Login")
        let passwords = app.buttons.matching(identifier: "Password")
        let password = passwords.element
        XCTAssertTrue(isPresent(password, within: 10))
        password.tap()
        XCTAssertTrue(app.staticTexts["Password copied"].waitForExistence(timeout: 5))
        let rows = passwords.allElementsBoundByAccessibilityElement
        guard let row = gestureTarget(rows) else { return }
        let maskedAfterCopy = row.value as? String == "hidden"
        XCTAssertTrue(maskedAfterCopy)
        row.press(forDuration: 1)
        let show = app.buttons["Show in Large Type"]
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Copy"].exists)
        show.tap()
        let largeType = app.navigationBars["Password"]
        XCTAssertTrue(largeType.waitForExistence(timeout: 5))
        largeType.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Reveal"].waitForExistence(timeout: 5))
        let maskedAfterDismissal = password.value as? String == "hidden"
        XCTAssertTrue(maskedAfterDismissal)
    }

    private func assertProtectedFieldsAreAbsent() {
        XCTAssertTrue(app.secureTextFields["Master Password"].waitForExistence(timeout: 10))
        assertNameAndTypeOnce(name: "Northwind", type: "Login")
        for name in ["Username", "Password", "Verification Code", "Website", "Reveal", "Hide", "Edit"] {
            XCTAssertFalse(app.buttons[name].exists)
        }
        for value in ["avery.chen", "vK9#mQ2$xL7!pR4&wZ8^nB3*", "https://northwind.example"] {
            let elements = app.descendants(matching: XCUIElement.ElementType.any)
            let matches = elements.matching(
                NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", value, value)
            )
            let exposed = matches.firstMatch.exists
            XCTAssertFalse(exposed)
        }
        XCTAssertFalse(date("Updated ").exists)
        XCTAssertFalse(date("Created ").exists)
    }

    private func assertConfirmationButtons(destructive title: String) {
        let cancelCount = app.buttons.matching(identifier: "Cancel").count
        XCTAssertGreaterThan(cancelCount, 0)
        XCTAssertEqual(cancelCount, 1)
        let cancel = app.buttons["Cancel"]
        let destructive = app.buttons[title]
        XCTAssertTrue(cancel.isHittable)
        XCTAssertTrue(destructive.isHittable)
        let overlap = cancel.frame.intersection(destructive.frame)
        XCTAssertTrue(overlap.isEmpty)
    }

    private func requestTrash() {
        app.navigationBars["Northwind"].buttons["More"].tap()
        let trash = app.buttons["Move to Trash"].firstMatch
        XCTAssertTrue(trash.waitForExistence(timeout: 5))
        trash.tap()
        XCTAssertTrue(app.staticTexts["You can restore it from Trash."].waitForExistence(timeout: 5))
        assertConfirmationButtons(destructive: "Move to Trash")
    }

    func testGatedDetailAllowsTrashCancellationWithoutEditAndClearsRevealsOnLeaving() {
        openItem("Northwind", fixture: "gated")
        assertProtectedFieldsAreAbsent()
        requestTrash()
        app.buttons["Cancel"].tap()
        assertProtectedFieldsAreAbsent()
        let field = app.secureTextFields["Master Password"]
        field.tap()
        field.typeText("MasterPassword!2026")
        app.buttons["Unlock"].tap()
        let reveal = app.buttons["Reveal"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Verification Code"].exists)
        XCTAssertTrue(date("Created ").exists)
        XCTAssertTrue(app.buttons["Edit"].exists)
        reveal.tap()
        XCTAssertTrue(app.staticTexts["vK9#mQ2$xL7!pR4&wZ8^nB3*"].waitForExistence(timeout: 5))
        app.navigationBars["Northwind"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Vault"].waitForExistence(timeout: 10))
        selectItem("Northwind")
        assertProtectedFieldsAreAbsent()
    }

    func testMoreConfirmsTrashAndSeparatesRestoreFromPermanentDeletion() {
        openItem("Northwind", fixture: "minimal")
        XCTAssertFalse(app.buttons["Move to Trash"].exists)
        requestTrash()
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Northwind"].buttons["Edit"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["In Trash"].exists)
        requestTrash()
        app.buttons["Move to Trash"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["In Trash"].waitForExistence(timeout: 10))
        XCTAssertTrue(date("Deleted ").exists)
        XCTAssertFalse(app.buttons["Edit"].exists)
        let more = app.navigationBars["Northwind"].buttons["More"]
        more.tap()
        XCTAssertFalse(app.buttons["Move to Trash"].exists)
        app.buttons["Delete Permanently"].tap()
        let warning = app.staticTexts["This item will be permanently removed and cannot be recovered."]
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        assertConfirmationButtons(destructive: "Delete Permanently")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["In Trash"].exists)
        more.tap()
        app.buttons["Restore Item"].tap()
        XCTAssertTrue(app.navigationBars["Northwind"].buttons["Edit"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["In Trash"].exists)
        XCTAssertFalse(date("Deleted ").exists)
    }
}
