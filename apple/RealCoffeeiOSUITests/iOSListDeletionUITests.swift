import XCTest

final class iOSListDeletionUITests: XCTestCase {
    @MainActor
    func testSwipingDeleteKeepsTheTrashedRowUntilConfirmed() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestLongFixture"]
        app.launch()
        let filters = app.scrollViews["categoryFilterBar"]
        XCTAssertTrue(filters.waitForExistence(timeout: 20))
        for _ in 0..<4 { filters.swipeLeft() }
        let trash = filters.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Trash'")).element
        XCTAssertTrue(trash.isHittable)
        trash.tap()

        let name = "Filler Note 16"
        let row = app.cells.containing(.staticText, identifier: name).element
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let delete = app.buttons["Delete"]
        let confirm = app.buttons["Delete Permanently"]
        let cancel = app.buttons["Cancel"]
        let warning = app.staticTexts["This item will be permanently removed and cannot be recovered."]
        row.swipeLeft()
        XCTAssertTrue(delete.isHittable)
        delete.tap()
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Permanently delete \"\(name)\"?"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "Cancel").count, 1)
        XCTAssertTrue(confirm.isHittable)
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()

        XCTAssertFalse(warning.exists)
        XCTAssertTrue(row.isHittable)
        if !delete.exists || !delete.isHittable {
            row.swipeLeft()
        }
        XCTAssertTrue(delete.isHittable)
        delete.tap()
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["No Items"].waitForExistence(timeout: 10))
        XCTAssertFalse(row.exists)
    }
}
