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
        XCTAssertTrue(isPresent(element, within: 10))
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
        let last = chip("Trash", in: bar)
        for _ in 0..<4 {
            bar.swipeLeft()
            if isFullyVisible(last, in: bar.frame) { return bar }
        }
        XCTFail("Trailing chip did not come into view")
        return bar
    }

    private func selectChip(_ title: String) throws {
        let bar = try scrollBarToEnd()
        let target = chip(title, in: bar)
        requirePresence(target)
        target.tap()
    }

    private func isFullyVisible(_ element: XCUIElement, in bounds: CGRect) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        return !frame.isEmpty && frame.minX >= bounds.minX && frame.maxX <= bounds.maxX && element.isHittable
    }

    private func waitForFullyVisibleChip(_ element: XCUIElement, in bar: XCUIElement) -> Bool {
        let bounds = bar.frame
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if isFullyVisible(element, in: bounds) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }

    private func assertVisibleChip(_ title: String, waitForChip: Bool = false) throws {
        let bar = try filterBar()
        let target = chip(title, in: bar)
        if waitForChip { requirePresence(target) }
        XCTAssertTrue(waitForFullyVisibleChip(target, in: bar))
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
        XCTAssertTrue(waitForFullyVisibleChip(trash, in: initialBar))
        trash.tap()
        let trashedNote = app.staticTexts["Filler Note 16"]
        requirePresence(trashedNote)

        let bar = try filterBar()
        let first = chip("All", in: bar)
        for _ in 0..<4 {
            bar.swipeRight()
            if isFullyVisible(first, in: bar.frame) { break }
        }
        XCTAssertTrue(waitForFullyVisibleChip(first, in: bar))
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
        try scrollPastFilterBar()
        try returnToFilterBar()
    }

    private func launchLongFixtureWithNotesSelectedAndListScrolledDown() throws {
        launchFixture(long: true)
        try selectChip("Notes")
        requirePresence(app.staticTexts["Filler Note 1"])
        try scrollPastFilterBar()
    }

    private func scrollPastFilterBar() throws {
        let list = try boundElement(app.collectionViews)
        let bar = app.scrollViews["categoryFilterBar"]
        let note = app.staticTexts["Filler Note 15"]
        XCTAssertTrue(bar.exists)
        for _ in 0..<6 {
            list.swipeUp()
            let pastBar = !bar.exists || bar.frame.maxY <= app.navigationBars["Vault"].frame.maxY
            if pastBar && note.exists && note.isHittable { return }
        }
        XCTFail("The filter bar did not leave the viewport with note 15 reachable")
    }

    private func returnToFilterBar() throws {
        let list = try boundElement(app.collectionViews)
        let bar = app.scrollViews["categoryFilterBar"]
        let navigation = app.navigationBars["Vault"]
        for _ in 0..<8 {
            if bar.exists && bar.frame.minY >= navigation.frame.maxY { break }
            list.swipeDown()
        }
        let returned = try filterBar()
        XCTAssertGreaterThanOrEqual(returned.frame.minY, navigation.frame.maxY)
        XCTAssertTrue(waitForFullyVisibleChip(chip("Notes", in: returned), in: returned))
    }

    func testSelectedChipStaysOnScreenAfterOpeningAnItemFromTheScrolledListAndGoingBack() throws {
        try launchLongFixtureWithNotesSelectedAndListScrolledDown()
        openItemAndGoBack("Filler Note 15")
        try returnToFilterBar()
    }

    func testSelectedChipStaysOnScreenAfterTabSwitchWhileTheListIsScrolled() throws {
        try launchLongFixtureWithNotesSelectedAndListScrolledDown()
        app.tabBars.buttons["Settings"].tap()
        requirePresence(app.navigationBars["Settings"])
        app.tabBars.buttons["Vault"].tap()
        try returnToFilterBar()
    }
}
