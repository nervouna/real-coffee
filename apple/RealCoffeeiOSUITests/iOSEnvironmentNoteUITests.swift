import XCTest

final class iOSEnvironmentNoteUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-rcEnvironmentNote"]
    }

    private func row(_ name: String) -> XCUIElement {
        let result = app.cells.containing(.staticText, identifier: name).element
        XCTAssertTrue(result.waitForExistence(timeout: 20))
        return result
    }

    private func assertMasked() {
        let markers = ["mountain-value", "delta-value", "private-marker", "REGION="]
        let predicates = markers.map {
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", $0, $0)
        }
        let predicate = NSCompoundPredicate(orPredicateWithSubpredicates: predicates)
        let matches = app.descendants(matching: .any).matching(predicate)
        XCTAssertFalse(matches.firstMatch.exists)
        XCTAssertFalse(app.buttons["Notes"].exists)
        XCTAssertFalse(app.staticTexts["Notes"].exists)
    }

    func testVariableCopyActionsLeaveTheBodyMasked() {
        app.launch()
        row("Workspace").tap()
        let firstIdentifier = "REGION, line 2"
        let first = app.buttons[firstIdentifier]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Secure Note"].exists)
        XCTAssertTrue(app.buttons["Team"].exists)
        let maskedBeforeCopy = first.value as? String == "Hidden value"
        XCTAssertTrue(maskedBeforeCopy)
        assertMasked()
        first.tap()
        XCTAssertTrue(app.staticTexts["Value copied"].waitForExistence(timeout: 5))
        let matches = app.buttons.matching(identifier: firstIdentifier).allElementsBoundByAccessibilityElement
        guard matches.count == 1, let target = matches.first else {
            XCTFail("Expected exactly one variable row after copying")
            return
        }
        guard target.exists, target.isEnabled, target.isHittable else {
            XCTFail("The variable row is not actionable after copying")
            return
        }
        let frame = target.frame
        guard !frame.isEmpty, app.frame.contains(frame) else {
            XCTFail("The variable row is not fully visible after copying")
            return
        }
        let maskedAfterCopy = target.value as? String == "Hidden value"
        XCTAssertTrue(maskedAfterCopy)
        target.press(forDuration: 1)
        let assignment = app.buttons["Copy KEY=VALUE"]
        XCTAssertTrue(assignment.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Copy Value"].exists)
        XCTAssertTrue(app.buttons["Reveal"].exists)
        assertMasked()
        assignment.tap()
        XCTAssertTrue(app.staticTexts["Assignment copied"].waitForExistence(timeout: 5))
        app.buttons["Actions for REGION, line 2"].tap()
        XCTAssertTrue(assignment.waitForExistence(timeout: 5))
        app.buttons["Copy Value"].tap()
        XCTAssertTrue(app.staticTexts["Value copied"].waitForExistence(timeout: 5))
        app.navigationBars["Workspace"].buttons["More"].tap()
        let copyAll = app.buttons["Copy All"]
        XCTAssertTrue(copyAll.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Move to Trash"].exists)
        copyAll.tap()
        XCTAssertTrue(app.staticTexts["Configuration copied"].waitForExistence(timeout: 5))
        assertMasked()
    }

    func testEyeAndNameFilterTargetOneOccurrenceAndKeepTheOtherHidden() {
        app.launch()
        row("Workspace").tap()
        let reveal = app.buttons["Reveal REGION, line 4"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 10))
        reveal.tap()
        XCTAssertTrue(app.buttons["Hide REGION, line 4"].waitForExistence(timeout: 5))
        let selectedValueRevealed = app.buttons["REGION, line 4"].value as? String == "delta-value"
        XCTAssertTrue(selectedValueRevealed)
        let firstValueMasked = app.buttons["REGION, line 2"].value as? String == "Hidden value"
        XCTAssertTrue(firstValueMasked)
        XCTAssertFalse(app.staticTexts["Value copied"].exists)
        app.buttons["Hide REGION, line 4"].tap()
        let find = app.textFields["Find Variable"]
        find.tap()
        find.typeText("reg")
        XCTAssertTrue(app.buttons["REGION, line 2"].exists)
        XCTAssertTrue(app.buttons["REGION, line 4"].exists)
        XCTAssertFalse(app.buttons["EMPTY"].exists)
        app.buttons["Clear variable search"].tap()
        find.tap()
        find.typeText("mountain")
        XCTAssertTrue(app.staticTexts["No matching variables"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["REGION, line 2"].exists)
        assertMasked()
    }

    @MainActor
    func testExportWarnsAboutAllVariablesAndCancelsWithoutUnmasking() {
        app.launch()
        row("Workspace").tap()
        let find = app.textFields["Find Variable"]
        XCTAssertTrue(find.waitForExistence(timeout: 10))
        find.tap()
        find.typeText("empty")
        XCTAssertTrue(app.buttons["REGION, line 2"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["EMPTY"].exists)
        app.navigationBars["Workspace"].buttons["More"].tap()
        let export = app.buttons["Export .env"]
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Copy All"].exists)
        export.tap()
        let warning = app.alerts["Export .env?"]
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        let plaintext = NSPredicate(format: "label CONTAINS %@", "All variables will be saved in plaintext")
        XCTAssertTrue(warning.staticTexts.matching(plaintext).firstMatch.exists)
        XCTAssertTrue(warning.buttons["Continue to Files"].exists)
        warning.buttons["Cancel"].tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Configuration copied"].exists)
        assertMasked()
    }

    func testProtectedConfigurationDoesNotOfferVariablesOrCopyAllBeforeVerification() {
        app.launchArguments.append("-rcEnvironmentReprompt")
        app.launch()
        let workspace = row("Workspace")
        XCTAssertFalse(workspace.staticTexts["3 variables"].exists)
        workspace.tap()
        XCTAssertTrue(app.secureTextFields["Master Password"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["Find Variable"].exists)
        XCTAssertFalse(app.buttons["REGION, line 2"].exists)
        XCTAssertFalse(app.buttons["Team"].exists)
        XCTAssertFalse(app.staticTexts["Variables"].exists)
        app.navigationBars["Workspace"].buttons["More"].tap()
        XCTAssertTrue(app.buttons["Move to Trash"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Copy All"].exists)
        XCTAssertFalse(app.buttons["Export .env"].exists)
        assertMasked()
    }

    @MainActor
    private func assertNoConfigurationSwipeCopy() throws {
        guard let row = boundVaultRow(named: "Workspace", in: app) else { return }
        let start = row.cell.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
        let end = start.withOffset(CGVector(dx: -row.frame.width / 2, dy: 0))
        let middle = row.frame.midY
        let from = start.screenPoint
        let to = end.screenPoint
        XCTAssertTrue(row.frame.contains(from) && row.frame.contains(to))
        XCTAssertTrue(from.y == middle && to.y == middle)
        XCTAssertTrue(from.x > row.frame.midX && to.x < row.frame.midX)
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        try assertTrashAction(on: row.frame)
        XCTAssertFalse(app.buttons["Copy"].exists)
    }

    @MainActor
    private func assertTrashAction(on row: CGRect) throws {
        let root = try XCTUnwrap(try? app.snapshot())
        var pending = Array(root.children.reversed())
        var titles = [CGRect]()
        var buttons = [any XCUIElementSnapshot]()
        while let element = pending.popLast() {
            pending.append(contentsOf: element.children.reversed())
            if element.elementType == .staticText, element.label == "Workspace" {
                titles.append(element.frame)
            }
            if element.elementType == .button, element.identifier == "Trash" || element.label == "Trash" {
                buttons.append(element)
            }
        }
        XCTAssertEqual(titles.count, 1)
        let title = try XCTUnwrap(titles.first)
        XCTAssertTrue(!title.isEmpty && title.minY >= row.minY && title.maxY <= row.maxY)
        let matches = buttons.filter { button in
            let frame = button.frame
            let center = CGPoint(x: frame.midX, y: frame.midY)
            return frame.minY <= row.midY && frame.maxY >= row.midY && row.contains(center)
        }
        XCTAssertEqual(matches.count, 1)
        let expected = try XCTUnwrap(matches.first)
        XCTAssertTrue(expected.isEnabled && !expected.frame.isEmpty)
        let targets = app.buttons.matching(identifier: "Trash")
        XCTAssertEqual(targets.count, buttons.count)
        let sameIdentity = buttons.filter {
            $0.identifier == expected.identifier && $0.label == expected.label
        }
        let actions: XCUIElementQuery
        if sameIdentity.count == 1 {
            let identity = NSPredicate(
                format: "identifier == %@ AND label == %@", expected.identifier, expected.label
            )
            actions = targets.matching(identity)
        } else {
            let rows = app.cells.containing(.staticText, identifier: "Workspace")
            XCTAssertEqual(rows.count, 1)
            actions = rows.element.buttons.matching(identifier: "Trash")
        }
        XCTAssertEqual(actions.count, 1)
        let trash = actions.element
        XCTAssertTrue(trash.isHittable)
        let current = try XCTUnwrap(try? trash.snapshot())
        XCTAssertTrue(current.identifier == expected.identifier && current.label == expected.label)
        XCTAssertTrue(current.isEnabled && current.frame == expected.frame)
    }

    @MainActor
    func testConfigurationHasNoSwipeCopyInAllOrNotes() throws {
        app.launch()
        try assertNoConfigurationSwipeCopy()
        app.terminate()
        app.launch()
        let login = row("Fixture Login")
        let filters = app.scrollViews["categoryFilterBar"]
        XCTAssertTrue(filters.waitForExistence(timeout: 20))
        let notes = filters.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Notes'")).element
        notes.tap()
        XCTAssertFalse(login.exists)
        try assertNoConfigurationSwipeCopy()
    }

    @MainActor
    func testProtectedEnvironmentHasNoCountOrSwipeCopyInEnvironments() throws {
        app.launchArguments.append("-rcEnvironmentReprompt")
        app.launch()
        let plain = row("Fixture Note")
        let filters = app.scrollViews["categoryFilterBar"]
        XCTAssertTrue(filters.waitForExistence(timeout: 20))
        filters.swipeLeft()
        let environments = filters.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Environments'")).element
        XCTAssertTrue(environments.isHittable)
        environments.tap()
        XCTAssertTrue(plain.waitForNonExistence(timeout: 5))
        XCTAssertFalse(row("Workspace").staticTexts["3 variables"].exists)
        try assertNoConfigurationSwipeCopy()
    }

    func testOrdinaryNoteStillOffersSwipeCopy() {
        app.launch()
        row("Fixture Note").swipeLeft()
        let copy = app.buttons["Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        XCTAssertTrue(app.staticTexts["Notes copied"].waitForExistence(timeout: 5))
    }
}
