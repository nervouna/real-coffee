import XCTest

final class iOSFilterBarEdgeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func filterBar() -> XCUIElement {
        let bar = app.scrollViews["categoryFilterBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        return bar
    }

    private func listColumn() -> XCUIElement {
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 20))
        return list
    }

    private func firstItemRow() -> XCUIElement {
        let row = app.cells.element(boundBy: 1)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        return row
    }

    func testFirstChipRestsInsetFromTheListCardLikeBefore() {
        let bar = filterBar()
        let first = bar.buttons.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertEqual(first.frame.minX, firstItemRow().frame.minX + 16, accuracy: 1)
        attachScreenshot("filter-bar-rest")
    }

    func testFilterBarMatchesExpectedEdgesAndChipsScroll() {
        let bar = filterBar()
        let expectedFrame = if #available(iOS 26.0, *) {
            listColumn().frame
        } else {
            firstItemRow().frame
        }
        XCTAssertEqual(bar.frame.minX, expectedFrame.minX, accuracy: 1)
        XCTAssertEqual(bar.frame.maxX, expectedFrame.maxX, accuracy: 1)
        let first = bar.buttons.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let restX = first.frame.minX
        bar.swipeLeft(velocity: .slow)
        XCTAssertLessThan(first.frame.minX, restX)
        attachScreenshot("filter-bar-scrolled")
        for _ in 0..<4 { bar.swipeLeft() }
        let last = bar.buttons.element(boundBy: bar.buttons.count - 1)
        XCTAssertEqual(last.frame.maxX, firstItemRow().frame.maxX - 16, accuracy: 1)
    }
}
