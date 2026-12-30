import XCTest

final class iOSEnvironmentSourceUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-rcEnvironmentNote"]
    }

    private func open() {
        app.launch()
        let row = app.cells.containing(.staticText, identifier: "Workspace").element
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
    }

    private var field: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "environmentSource").firstMatch
    }

    private func appendLine() {
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.8)).tap()
        let original = field.value as? String
        let addition = "\nEXTRA=edited"
        field.typeText(addition)
        let appended = original.map { (field.value as? String) == $0 + addition } ?? false
        XCTAssertTrue(appended)
        let save = app.navigationBars["Edit Source"].buttons["Save"]
        XCTAssertTrue(save.isHittable)
        if app.keyboards.firstMatch.exists {
            let aboveKeyboard = save.frame.maxY < app.keyboards.firstMatch.frame.minY
            XCTAssertTrue(aboveKeyboard)
        }
    }

    func testSourceViewerEditsAndReturnsToNewMaskedRows() {
        open()
        XCTAssertTrue(app.buttons["REGION, line 2"].waitForExistence(timeout: 10))
        app.navigationBars["Workspace"].buttons["More"].tap()
        let view = app.buttons["View Source"]
        XCTAssertTrue(view.waitForExistence(timeout: 5))
        view.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let viewer = app.navigationBars["View Source"]
        XCTAssertTrue(viewer.buttons["Done"].isHittable)
        XCTAssertFalse(viewer.buttons["Save"].exists)
        viewer.buttons["Edit"].tap()
        let editor = app.navigationBars["Edit Source"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        appendLine()
        editor.buttons["Save"].tap()
        let newRow = app.buttons["EXTRA"]
        XCTAssertTrue(newRow.waitForExistence(timeout: 10))
        let newRowMasked = newRow.value as? String == "Hidden value"
        let existingRowMasked = app.buttons["REGION, line 2"].value as? String == "Hidden value"
        XCTAssertTrue(newRowMasked)
        XCTAssertTrue(existingRowMasked)
        XCTAssertFalse(field.exists)
        XCTAssertFalse(app.staticTexts["Notes"].exists)
    }

    func testDirectEditCanVisitMetadataAndCancelWithoutChangingTheNote() {
        open()
        XCTAssertTrue(app.buttons["REGION, line 2"].waitForExistence(timeout: 10))
        app.navigationBars["Workspace"].buttons["Edit"].tap()
        let editor = app.navigationBars["Edit Source"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.buttons["Details"].tap()
        let details = app.navigationBars["Item Details"]
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["Name"].exists)
        details.buttons["Done"].tap()
        appendLine()
        editor.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["REGION, line 4"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["EXTRA"].exists)
        XCTAssertFalse(field.exists)
    }

    func testProtectedSourceCannotBeOpenedBeforeVerification() {
        app.launchArguments.append("-rcEnvironmentReprompt")
        open()
        XCTAssertTrue(app.secureTextFields["Master Password"].waitForExistence(timeout: 10))
        let bar = app.navigationBars["Workspace"]
        XCTAssertFalse(bar.buttons["Edit"].exists)
        bar.buttons["More"].tap()
        XCTAssertTrue(app.buttons["Move to Trash"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["View Source"].exists)
        XCTAssertFalse(field.exists)
    }
}
