import XCTest

final class iOSWatchtowerSummaryTests: XCTestCase {
    @MainActor
    func testSummaryRowsKeepEachCountWithItsLabel() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-rcDetail-long"]
        app.launch()
        let tab = app.tabBars.buttons["Watchtower"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.navigationBars["Watchtower"].waitForExistence(timeout: 10))
        let expected = [
            ("Total Logins", "1"),
            ("Weak Passwords", "0"),
            ("Reused Passwords", "0"),
            ("Missing 2FA", "1"),
            ("Old Passwords (> 1 year)", "0"),
            ("Unsecured HTTP Sites", "0"),
        ]
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.cells.element(boundBy: expected.count - 1).waitForExistence(timeout: 10))
        let cells = descendants(of: try list.snapshot()).filter { $0.elementType == .cell }
        let rows = cells.sorted { $0.frame.minY < $1.frame.minY }.prefix(expected.count)
        XCTAssertEqual(rows.count, expected.count)
        let first = try XCTUnwrap(rows.first)
        for (row, pair) in zip(rows, expected) {
            let (title, count) = pair
            XCTAssertEqual(row.frame.minX, first.frame.minX, accuracy: 1, title)
            XCTAssertEqual(row.frame.maxX, first.frame.maxX, accuracy: 1, title)
            XCTAssertGreaterThanOrEqual(row.frame.height, 44, title)
            let elements = descendants(of: row)
            var text = Set<String>()
            for element in elements {
                text.formUnion(element.label.components(separatedBy: ", "))
                if let value = element.value as? String {
                    text.insert(value)
                }
            }
            XCTAssertTrue(text.contains(title), title)
            let numbers = text.filter { Int($0) != nil }
            XCTAssertEqual(numbers, Set([count]), title)
        }
    }

    @MainActor
    private func descendants(of root: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] {
        var elements = [root]
        var index = 0
        while index < elements.count {
            let children = elements[index].children
            elements.append(contentsOf: children)
            index += 1
        }
        return elements
    }
}
