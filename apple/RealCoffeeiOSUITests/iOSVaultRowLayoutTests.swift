import XCTest

final class iOSVaultRowLayoutTests: XCTestCase {
    func testTitleWithoutSubtitleIsCenteredAtTwoLineRowHeight() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-rcUITestEmptyNote"]
        app.launch()

        let note = app.cells.containing(.staticText, identifier: "Fixture Note").firstMatch
        let login = app.cells.containing(.staticText, identifier: "Fixture Login").firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 20))
        XCTAssertTrue(login.waitForExistence(timeout: 10))
        XCTAssertTrue(login.staticTexts["alice@example.com"].exists)

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "vault-row-centering"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertEqual(note.frame.height, login.frame.height, accuracy: 1)
        XCTAssertLessThan(login.staticTexts["Fixture Login"].frame.midY, login.frame.midY)
        XCTAssertEqual(note.staticTexts["Fixture Note"].frame.midY, note.frame.midY, accuracy: 1)
    }
}
