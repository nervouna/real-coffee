import XCTest

final class iOSWatchtowerSummaryTests: XCTestCase {
    @MainActor
    private func openWatchtower(_ fixture: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", fixture]
        app.launch()
        let tab = app.tabBars.buttons["Watchtower"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.navigationBars["Watchtower"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.collectionViews.firstMatch.cells.firstMatch.waitForExistence(timeout: 10))
        return app
    }

    @MainActor
    func testReadOnlySummaryKeepsZeroValuesWithTheirLabels() throws {
        let app = openWatchtower("-rcDetail-long")
        try checkOverview(in: app, values: ["1", "0", "0", "1", "0", "0"])
    }

    @MainActor
    private func checkOverview(in app: XCUIApplication, values: [String]) throws {
        let cell = app.collectionViews.firstMatch.cells.firstMatch
        let labels = [
            "Total Logins", "Weak Passwords", "Logins with Reused Passwords",
            "Missing 2FA", "Passwords at least 365 days old", "Unsecured HTTP Sites",
        ]
        let snapshot = try cell.snapshot()
        let elements = descendants(of: snapshot)
        let affordances: Set<XCUIElement.ElementType> = [.button, .link, .image]
        XCTAssertFalse(elements.contains { affordances.contains($0.elementType) })
        XCTAssertTrue(app.frame.contains(snapshot.frame))
        XCTAssertLessThan(snapshot.frame.height, 6 * 44)
        XCTAssertEqual(values.count, labels.count)
        var frames = [CGRect]()
        for (label, value) in zip(labels, values) {
            let matches = elements.filter { $0.label == label }
            XCTAssertEqual(matches.count, 1, label)
            let metric = try XCTUnwrap(matches.first)
            XCTAssertEqual(metric.value as? String, value, label)
            XCTAssertTrue(snapshot.frame.contains(metric.frame), label)
            XCTAssertGreaterThanOrEqual(metric.frame.height, 40, label)
            frames.append(metric.frame)
        }
        for index in 0..<3 {
            let upper = frames[index]
            let lower = frames[index + 3]
            XCTAssertEqual(upper.midX, lower.midX, accuracy: 1)
            XCTAssertEqual(upper.midY, frames[0].midY, accuracy: 1)
            XCTAssertEqual(lower.midY, frames[3].midY, accuracy: 1)
            XCTAssertLessThan(upper.maxY, lower.minY)
            if index > 0 {
                XCTAssertLessThan(frames[index - 1].maxX, upper.minX)
                XCTAssertLessThan(frames[index + 2].maxX, lower.minX)
            }
        }
        cell.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(app.navigationBars["Watchtower"].exists)
        XCTAssertEqual(cell.frame, snapshot.frame)
    }

    @MainActor
    func testGroupedFindingsOpenTheirOwnDetailsAndKeepReprompt() throws {
        let app = openWatchtower("-rcWatchtower")
        try checkOverview(in: app, values: ["6", "2", "3", "4", "1", "5"])
        let rows = app.collectionViews.firstMatch.cells
        let first = rows.element(boundBy: 1)
        let second = rows.element(boundBy: 2)
        let reused = rows.element(boundBy: 3)
        XCTAssertEqual(first.frame.maxY, second.frame.minY, accuracy: 0.5)
        XCTAssertGreaterThan(reused.frame.minY, second.frame.maxY)
        XCTAssertEqual(reused.frame.maxY, rows.element(boundBy: 4).frame.minY, accuracy: 0.5)
        for (row, name) in [(first, "Ash"), (second, "Birch"), (reused, "Cedar")] {
            let content = descendants(of: try row.snapshot()).map { $0.label }.joined(separator: " ")
            XCTAssertTrue(content.contains(name))
            if name == "Cedar" {
                XCTAssertTrue(content.contains("Group 1 (3 items)"))
            } else {
                XCTAssertTrue(content.contains("Common password"))
                XCTAssertTrue(content.contains("Very Weak"))
            }
            XCTAssertTrue(row.isHittable)
            row.tap()
            let bar = app.navigationBars[name]
            XCTAssertTrue(bar.waitForExistence(timeout: 10))
            if name == "Birch" {
                XCTAssertTrue(app.secureTextFields["Master Password"].waitForExistence(timeout: 5))
                XCTAssertFalse(app.buttons["Reveal"].exists)
                XCTAssertFalse(bar.buttons["Edit"].exists)
            } else {
                XCTAssertTrue(app.buttons["Reveal"].waitForExistence(timeout: 5))
                XCTAssertTrue(bar.buttons["Edit"].exists)
            }
            bar.buttons.firstMatch.tap()
            XCTAssertTrue(app.navigationBars["Watchtower"].waitForExistence(timeout: 10))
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
