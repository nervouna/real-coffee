import XCTest

final class iOSSelectedChipVisibleTests: XCTestCase {
    private var app: XCUIApplication!

    private func launchFixture(long: Bool = false, environment: Bool = false) {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [long ? "-rcUITestLongFixture" : "-rcUITestFixture"]
        if environment { app.launchArguments.append("-rcEnvironmentNote") }
        app.launch()
    }

    private func requirePresence(_ element: XCUIElement) {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: 10))
    }

    private func boundElement(_ query: XCUIElementQuery, timeout: TimeInterval? = nil) throws -> XCUIElement {
        var elements = query.allElementsBoundByAccessibilityElement
        if elements.isEmpty, let timeout {
            XCTAssertTrue(query.firstMatch.waitForExistence(timeout: timeout))
            elements = query.allElementsBoundByAccessibilityElement
        }
        XCTAssertEqual(elements.count, 1)
        return try XCTUnwrap(elements.first)
    }

    private func filterBar() throws -> XCUIElement {
        try boundElement(app.scrollViews.matching(identifier: "categoryFilterBar"), timeout: 20)
    }

    private func chip(_ title: String, in bar: XCUIElement) -> XCUIElement {
        bar.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func scrollBarToEnd() throws -> XCUIElement {
        let bar = try filterBar()
        for _ in 0..<4 { bar.swipeLeft() }
        return bar
    }

    private func selectChip(_ title: String) throws {
        let bar = try scrollBarToEnd()
        let target = chip(title, in: bar)
        requirePresence(target)
        target.tap()
    }

    private func isFullyVisible(_ element: XCUIElement, in bar: XCUIElement) -> Bool {
        let bounds = bar.frame
        let deadline = Date().addingTimeInterval(5)
        repeat {
            let frame = element.frame
            if frame.minX >= bounds.minX && frame.maxX <= bounds.maxX && element.isHittable {
                return true
            }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }

    private func assertVisibleChip(_ title: String, waitForChip: Bool = false) throws {
        let bar = try filterBar()
        let target = chip(title, in: bar)
        if waitForChip { requirePresence(target) }
        XCTAssertTrue(isFullyVisible(target, in: bar))
    }

    private func openItemAndGoBack(_ name: String) {
        let row = app.staticTexts[name]
        requirePresence(row)
        row.tap()
        let bar = app.navigationBars[name]
        requirePresence(bar)
        bar.buttons.firstMatch.tap()
        requirePresence(app.navigationBars["Vault"])
    }

    func testSelectedLastChipStaysOnScreenAfterOpeningAnItemAndGoingBack() throws {
        launchFixture()
        try selectChip("Cards")
        openItemAndGoBack("Fixture Card")
        try assertVisibleChip("Cards", waitForChip: true)
    }

    func testEnvironmentsAndNotesOpenTheSameMaskedItemAndKeepTheSelectedChipVisible() throws {
        launchFixture(environment: true)
        try selectChip("Environments")
        let bar = try filterBar()
        XCTAssertTrue(chip("Environments", in: bar).label.contains("1"))
        XCTAssertTrue(chip("Notes", in: bar).label.contains("2"))
        for title in ["Environments", "Notes"] {
            let row = app.staticTexts["Workspace"]
            requirePresence(row)
            XCTAssertEqual(app.staticTexts["Fixture Note"].exists, title == "Notes")
            row.tap()
            let variable = app.buttons["REGION, line 2"]
            requirePresence(variable)
            XCTAssertEqual(variable.value as? String, "Hidden value")
            XCTAssertEqual(app.buttons["REGION, line 4"].value as? String, "Hidden value")
            app.navigationBars["Workspace"].buttons.firstMatch.tap()
            requirePresence(app.navigationBars["Vault"])
            try assertVisibleChip(title, waitForChip: true)
            if title == "Environments" {
                let returned = try filterBar()
                returned.swipeRight()
                chip("Notes", in: returned).tap()
            }
        }
    }

    func testReturningFromAnItemRevealsTheManuallyScrolledAwayLastChip() throws {
        launchFixture(long: true)
        let initialBar = try scrollBarToEnd()
        let trash = chip("Trash", in: initialBar)
        XCTAssertTrue(isFullyVisible(trash, in: initialBar))
        trash.tap()
        let trashedNote = app.staticTexts["Filler Note 16"]
        requirePresence(trashedNote)

        let bar = try filterBar()
        for _ in 0..<4 { bar.swipeRight() }
        XCTAssertTrue(isFullyVisible(chip("All", in: bar), in: bar))
        XCTAssertFalse(chip("Trash", in: bar).frame.intersects(bar.frame))
        XCTAssertTrue(trashedNote.isHittable)

        openItemAndGoBack("Filler Note 16")
        requirePresence(app.staticTexts["Filler Note 16"])
        try assertVisibleChip("Trash")
    }

    func testSelectingAChipScrollsItFullyIntoView() throws {
        launchFixture()
        try selectChip("Cards")
        try assertVisibleChip("Cards")
    }

    func testSelectedLastChipStaysOnScreenAfterLeavingTheVaultTabAndComingBack() throws {
        launchFixture()
        try selectChip("Cards")
        app.tabBars.buttons["Settings"].tap()
        requirePresence(app.navigationBars["Settings"])
        app.tabBars.buttons["Vault"].tap()
        try assertVisibleChip("Cards", waitForChip: true)
    }

    func testSelectionChangedByCreatingAFolderBringsTheFirstChipBackIntoView() throws {
        launchFixture()
        try selectChip("Cards")
        app.navigationBars["Vault"].buttons["All Folders"].tap()
        let newFolder = app.buttons["New Folder"]
        requirePresence(newFolder)
        newFolder.tap()
        let field = app.alerts["New Folder"].textFields.firstMatch
        requirePresence(field)
        field.typeText("Chip Visibility")
        app.alerts["New Folder"].buttons["Create"].tap()
        try assertVisibleChip("All")
    }

    private func waitForEitherFillerNote() -> Bool {
        let note15 = app.staticTexts["Filler Note 15"]
        let note1 = app.staticTexts["Filler Note 1"]
        let deadline = Date().addingTimeInterval(10)
        repeat {
            if note15.exists || note1.exists {
                return true
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                Thread.sleep(forTimeInterval: min(0.25, remaining))
            }
        } while Date() < deadline
        return false
    }

    func testSelectedChipStaysOnScreenAfterScrollingTheListFarEnoughToReleaseTheBarAndBack() throws {
        launchFixture(long: true)
        try selectChip("Notes")
        XCTAssertTrue(waitForEitherFillerNote())
        let list = try boundElement(app.collectionViews)
        for _ in 0..<6 { list.swipeUp() }
        for _ in 0..<8 { list.swipeDown() }
        let bar = try filterBar()
        requirePresence(bar)
        XCTAssertTrue(isFullyVisible(chip("Notes", in: bar), in: bar))
    }

    private func launchLongFixtureWithNotesSelectedAndListScrolledDown() throws {
        launchFixture(long: true)
        try selectChip("Notes")
        requirePresence(app.staticTexts["Filler Note 1"])
        let list = try boundElement(app.collectionViews)
        for _ in 0..<6 { list.swipeUp() }
    }

    func testSelectedChipStaysOnScreenAfterOpeningAnItemFromTheScrolledListAndGoingBack() throws {
        try launchLongFixtureWithNotesSelectedAndListScrolledDown()
        openItemAndGoBack("Filler Note 15")
        let list = try boundElement(app.collectionViews)
        for _ in 0..<8 { list.swipeDown() }
        try assertVisibleChip("Notes")
    }

    func testSelectedChipStaysOnScreenAfterTabSwitchWhileTheListIsScrolled() throws {
        try launchLongFixtureWithNotesSelectedAndListScrolledDown()
        app.tabBars.buttons["Settings"].tap()
        requirePresence(app.navigationBars["Settings"])
        app.tabBars.buttons["Vault"].tap()
        let list = try boundElement(app.collectionViews)
        for _ in 0..<8 { list.swipeDown() }
        try assertVisibleChip("Notes")
    }
}
