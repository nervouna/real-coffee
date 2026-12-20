import XCTest

final class iOSSelectedChipVisibleTests: XCTestCase {
    private var app: XCUIApplication!

    private func launchFixture(long: Bool = false) {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [long ? "-rcUITestLongFixture" : "-rcUITestFixture"]
        app.launch()
    }

    private func filterBar() -> XCUIElement {
        let bar = app.scrollViews["categoryFilterBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        return bar
    }

    private func chip(_ title: String) -> XCUIElement {
        filterBar().buttons.containing(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func scrollBarToEnd() {
        let bar = filterBar()
        for _ in 0..<4 { bar.swipeLeft() }
    }

    private func isFullyVisible(_ element: XCUIElement) -> Bool {
        let bar = filterBar().frame
        let deadline = Date().addingTimeInterval(5)
        repeat {
            let frame = element.frame
            if frame.minX >= bar.minX && frame.maxX <= bar.maxX && element.isHittable {
                return true
            }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }

    private func openItemAndGoBack(_ name: String) {
        let row = app.staticTexts[name]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let bar = app.navigationBars[name]
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Vault"].waitForExistence(timeout: 10))
    }

    func testSelectedLastChipStaysOnScreenAfterOpeningAnItemAndGoingBack() {
        launchFixture()
        scrollBarToEnd()
        let cards = chip("Cards")
        XCTAssertTrue(cards.waitForExistence(timeout: 10))
        cards.tap()
        openItemAndGoBack("Fixture Card")
        XCTAssertTrue(chip("Cards").waitForExistence(timeout: 10))
        XCTAssertTrue(isFullyVisible(chip("Cards")))
    }

    func testReturningFromAnItemRevealsTheManuallyScrolledAwayLastChip() {
        launchFixture(long: true)
        scrollBarToEnd()
        let trash = chip("Trash")
        XCTAssertTrue(isFullyVisible(trash))
        trash.tap()
        let trashedNote = app.staticTexts["Filler Note 16"]
        XCTAssertTrue(trashedNote.waitForExistence(timeout: 10))

        let bar = filterBar()
        for _ in 0..<4 { bar.swipeRight() }
        XCTAssertTrue(isFullyVisible(chip("All")))
        XCTAssertFalse(trash.frame.intersects(bar.frame))
        XCTAssertTrue(trashedNote.isHittable)

        openItemAndGoBack("Filler Note 16")
        XCTAssertTrue(trashedNote.waitForExistence(timeout: 10))
        XCTAssertTrue(isFullyVisible(chip("Trash")))
    }

    func testSelectingAChipScrollsItFullyIntoView() {
        launchFixture()
        scrollBarToEnd()
        let cards = chip("Cards")
        XCTAssertTrue(cards.waitForExistence(timeout: 10))
        cards.tap()
        XCTAssertTrue(isFullyVisible(chip("Cards")))
    }

    func testSelectedLastChipStaysOnScreenAfterLeavingTheVaultTabAndComingBack() {
        launchFixture()
        scrollBarToEnd()
        let cards = chip("Cards")
        XCTAssertTrue(cards.waitForExistence(timeout: 10))
        cards.tap()
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Vault"].tap()
        XCTAssertTrue(chip("Cards").waitForExistence(timeout: 10))
        XCTAssertTrue(isFullyVisible(chip("Cards")))
    }

    func testSelectionChangedByCreatingAFolderBringsTheFirstChipBackIntoView() {
        launchFixture()
        scrollBarToEnd()
        let cards = chip("Cards")
        XCTAssertTrue(cards.waitForExistence(timeout: 10))
        cards.tap()
        app.navigationBars["Vault"].buttons["All Folders"].tap()
        let newFolder = app.buttons["New Folder"]
        XCTAssertTrue(newFolder.waitForExistence(timeout: 10))
        newFolder.tap()
        let field = app.alerts["New Folder"].textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.typeText("Chip Visibility")
        app.alerts["New Folder"].buttons["Create"].tap()
        XCTAssertTrue(isFullyVisible(chip("All")))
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

    func testSelectedChipStaysOnScreenAfterScrollingTheListFarEnoughToReleaseTheBarAndBack() {
        launchFixture(long: true)
        scrollBarToEnd()
        let notes = chip("Notes")
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
        notes.tap()
        XCTAssertTrue(waitForEitherFillerNote())
        let list = app.collectionViews.firstMatch
        for _ in 0..<6 { list.swipeUp() }
        for _ in 0..<8 { list.swipeDown() }
        XCTAssertTrue(filterBar().waitForExistence(timeout: 10))
        XCTAssertTrue(isFullyVisible(chip("Notes")))
    }

    private func launchLongFixtureWithNotesSelectedAndListScrolledDown() {
        launchFixture(long: true)
        scrollBarToEnd()
        let notes = chip("Notes")
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
        notes.tap()
        XCTAssertTrue(app.staticTexts["Filler Note 1"].waitForExistence(timeout: 10))
        for _ in 0..<6 { app.collectionViews.firstMatch.swipeUp() }
    }

    func testSelectedChipStaysOnScreenAfterOpeningAnItemFromTheScrolledListAndGoingBack() {
        launchLongFixtureWithNotesSelectedAndListScrolledDown()
        openItemAndGoBack("Filler Note 15")
        for _ in 0..<8 { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertTrue(isFullyVisible(chip("Notes")))
    }

    func testSelectedChipStaysOnScreenAfterTabSwitchWhileTheListIsScrolled() {
        launchLongFixtureWithNotesSelectedAndListScrolledDown()
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Vault"].tap()
        for _ in 0..<8 { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertTrue(isFullyVisible(chip("Notes")))
    }
}
