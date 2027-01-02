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
        try checkValues(in: app, expected: ["1", "0", "0", "1", "0", "0"])
    }

    @MainActor
    func testPopulatedSummaryPairsAllSixAccessibleValuesWithTheirLabels() throws {
        let app = openWatchtower("-rcWatchtower")
        try checkValues(in: app, expected: ["6", "2", "3", "4", "1", "5"])
    }

    @MainActor
    private func checkValues(in app: XCUIApplication, expected: [String]) throws {
        let labels = [
            "Total Logins", "Weak Passwords", "Logins with Reused Passwords",
            "Missing 2FA", "Passwords at least 365 days old", "Unsecured HTTP Sites",
        ]
        let (cell, metrics) = try overview(in: app.collectionViews.firstMatch)
        let measurements = descendants(of: cell).filter { element in
            guard let value = element.value as? String else { return false }
            return Int(value) != nil
        }
        XCTAssertEqual(measurements.count, labels.count, "Expected six numeric values in the overview")
        XCTAssertEqual(metrics.count, labels.count)
        XCTAssertEqual(metrics.count, expected.count)
        for (index, metric) in metrics.enumerated() {
            let matches = measurements.filter { $0.label == labels[index] }
            XCTAssertEqual(matches.count, 1, "Accessible measurement count at position \(index)")
            let measurement = try XCTUnwrap(matches.first)
            XCTAssertTrue(measurement.identifier == metric.identifier, "Metric identity at position \(index)")
            XCTAssertEqual(measurement.frame, metric.frame)
            XCTAssertTrue(metric.label == labels[index], "Accessible label at position \(index)")
            XCTAssertTrue(metric.value as? String == expected[index], "Accessible value at position \(index)")
        }
    }

    @MainActor
    private func overview(in list: XCUIElement) throws -> (any XCUIElementSnapshot, [any XCUIElementSnapshot]) {
        let elements = descendants(of: try list.snapshot())
        let metrics = try orderedMetrics(in: elements)
        let cells = elements.filter { cell in
            cell.elementType == .cell && metrics.allSatisfy { cell.frame.contains($0.frame) }
        }
        XCTAssertEqual(cells.count, 1, "All metrics must share a single native cell")
        return (try XCTUnwrap(cells.first), metrics)
    }

    @MainActor
    private func orderedMetrics(in elements: [any XCUIElementSnapshot]) throws -> [any XCUIElementSnapshot] {
        let metrics = elements.filter { $0.identifier.hasPrefix("watchtowerMetric") }
        XCTAssertEqual(metrics.count, 6, "Expected six individually accessible metrics")
        return try (0..<6).map { index in
            let matches = metrics.filter { $0.identifier == "watchtowerMetric\(index)" }
            XCTAssertEqual(matches.count, 1, "Metric count at position \(index)")
            return try XCTUnwrap(matches.first)
        }
    }

    @MainActor
    func testOverviewIsOneReadOnlySurfaceWithTwoRowsOfThreeMetrics() throws {
        for fixture in ["-rcDetail-long", "-rcWatchtower"] {
            let app = openWatchtower(fixture)
            let list = app.collectionViews.firstMatch
            let (cell, metrics) = try overview(in: list)
            let frames = metrics.map { $0.frame }
            let affordances: Set<XCUIElement.ElementType> = [.button, .link, .image]
            XCTAssertFalse(descendants(of: cell).contains { affordances.contains($0.elementType) })
            XCTAssertTrue(app.frame.contains(cell.frame))
            XCTAssertLessThan(cell.frame.height, 6 * 44)
            for (index, frame) in frames.enumerated() {
                XCTAssertFalse(frame.isEmpty, "Empty metric at position \(index)")
                XCTAssertGreaterThanOrEqual(frame.height, 40, "Metric height at position \(index)")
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
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let point = origin.withOffset(CGVector(dx: frames[1].midX - app.frame.minX, dy: frames[1].midY - app.frame.minY))
            XCTAssertTrue(frames[1].contains(point.screenPoint))
            point.tap()
            XCTAssertTrue(app.navigationBars["Watchtower"].exists)
            let (updated, current) = try overview(in: list)
            XCTAssertEqual(current.map { $0.frame }, frames)
            XCTAssertEqual(updated.frame, cell.frame)
            app.terminate()
        }
    }

    @MainActor
    func testGroupedFindingsOpenTheirOwnDetailsAndKeepReprompt() throws {
        let app = openWatchtower("-rcWatchtower")
        let list = app.collectionViews.firstMatch
        let cells = descendants(of: try list.snapshot()).filter { $0.elementType == .cell }
        let ash = try finding(named: "Ash", in: cells)
        let birch = try finding(named: "Birch", in: cells)
        let cedar = try finding(named: "Cedar", in: cells)
        let elm = try finding(named: "Elm", in: cells)
        XCTAssertEqual(ash.frame.maxY, birch.frame.minY, accuracy: 0.5)
        XCTAssertGreaterThan(cedar.frame.minY, birch.frame.maxY)
        XCTAssertEqual(cedar.frame.maxY, elm.frame.minY, accuracy: 0.5)
        for name in ["Ash", "Birch", "Cedar"] {
            let rows = list.cells
            let current = descendants(of: try list.snapshot()).filter { $0.elementType == .cell }
            let expected = try finding(named: name, in: current)
            let indices = current.indices.filter { current[$0].frame == expected.frame }
            XCTAssertEqual(indices.count, 1, "Unique finding frame")
            let row = rows.element(boundBy: try XCTUnwrap(indices.first))
            let bound = try row.snapshot()
            XCTAssertEqual(bound.frame, expected.frame)
            XCTAssertTrue(matches(bound, name: name))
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
    private func finding(named name: String, in cells: [any XCUIElementSnapshot]) throws -> any XCUIElementSnapshot {
        let matches = cells.filter { self.matches($0, name: name) }
        XCTAssertEqual(matches.count, 1, "Expected one matching finding for \(name)")
        return try XCTUnwrap(matches.first)
    }

    @MainActor
    private func matches(_ cell: any XCUIElementSnapshot, name: String) -> Bool {
        let content = descendants(of: cell).map { $0.label }.joined(separator: " ")
        guard content.contains(name) else { return false }
        if name == "Cedar" || name == "Elm" {
            return content.contains("Group 1 (3 items)")
        }
        return content.contains("Common password") && content.contains("Very Weak")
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
