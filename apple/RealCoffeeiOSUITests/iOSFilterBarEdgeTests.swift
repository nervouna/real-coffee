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

    func testFilterBarSpansTheFullWidthAndFirstChipRestsAtTheMargin() {
        let bar = filterBar()
        let window = app.windows.firstMatch.frame
        XCTAssertEqual(bar.frame.minX, window.minX, accuracy: 1)
        XCTAssertEqual(bar.frame.maxX, window.maxX, accuracy: 1)
        let first = bar.buttons.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertEqual(first.frame.minX, window.minX + 16, accuracy: 1)
        attachScreenshot("filter-bar-rest")
    }

    func testFilterBarScrolledHalfwayLeavesChipsAtTheScreenEdge() {
        let bar = filterBar()
        let window = app.windows.firstMatch.frame
        let first = bar.buttons.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let restX = first.frame.minX
        bar.swipeLeft(velocity: .slow)
        XCTAssertLessThan(first.frame.minX, restX)
        XCTAssertEqual(bar.frame.maxX, window.maxX, accuracy: 1)
        attachScreenshot("filter-bar-scrolled")
    }
}
