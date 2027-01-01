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
        let titles = Set(expected.map { $0.0 })
        var rows: [(frame: CGRect, content: CGRect, text: Set<String>)] = []
        for cell in descendants(of: try list.snapshot()) where cell.elementType == .cell {
            var text = Set<String>()
            var content = CGRect.null
            for element in descendants(of: cell) {
                if element.elementType == .staticText {
                    content = content.union(element.frame)
                }
                text.formUnion(element.label.components(separatedBy: ", "))
                if let value = element.value as? String {
                    text.insert(value)
                }
            }
            if !text.isDisjoint(with: titles) {
                rows.append((cell.frame, content, text))
            }
        }
        rows.sort { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(rows.count, expected.count)
        let first = try XCTUnwrap(rows.first)
        for (row, pair) in zip(rows, expected) {
            let (title, count) = pair
            XCTAssertEqual(row.text.intersection(titles), Set([title]), title)
            let numbers = row.text.filter { Int($0) != nil }
            XCTAssertEqual(numbers, Set([count]), title)
            XCTAssertEqual(row.frame.minX, first.frame.minX, accuracy: 1, title)
            XCTAssertEqual(row.frame.maxX, first.frame.maxX, accuracy: 1, title)
            XCTAssertGreaterThanOrEqual(row.frame.height, 44, title)
        }
        for (above, below) in zip(rows, rows.dropFirst()) {
            XCTAssertGreaterThanOrEqual(below.frame.minY - above.frame.minY, 44)
            XCTAssertGreaterThanOrEqual(below.frame.maxY - above.frame.maxY, 44)
            XCTAssertFalse(above.content.isEmpty || below.content.isEmpty)
            XCTAssertLessThanOrEqual(above.content.maxY, below.content.minY)
            if above.frame.maxY > below.frame.minY {
                XCTAssertEqual(above.frame, above.frame.integral)
                XCTAssertEqual(below.frame, below.frame.integral)
                XCTAssertEqual(above.frame.maxY - below.frame.minY, 1)
            }
            XCTAssertLessThanOrEqual(above.frame.maxY, below.frame.minY)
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
