import UIKit
import XCTest

final class iOSCopyConfirmationTests: XCTestCase {
    @MainActor
    func testCardAndGeneratorCopiesLeaveTheTabBarAvailable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        copyNumber(in: app, timer: "-rcLongCopyTimer")
        assertConfirmation("Card Number copied", in: app)

        let generator = app.tabBars.buttons["Generator"]
        XCTAssertTrue(generator.isHittable)
        generator.tap()
        let copy = app.buttons["Copy Password"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        XCTAssertTrue(generator.isSelected)
        XCTAssertTrue(app.staticTexts["Card Number copied"].exists)
        XCTAssertTrue(copy.isHittable)
        copy.tap()
        assertConfirmation("Password copied", in: app)
        XCTAssertFalse(app.staticTexts["Card Number copied"].exists)

        let confirmation = app.otherElements["clipboardConfirmation"]
        app.buttons["Dismiss copy confirmation"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        copy.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        app.buttons["Clear"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))

        copy.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        let lock = app.buttons["Lock Vault"]
        XCTAssertTrue(lock.waitForExistence(timeout: 10))
        XCTAssertTrue(settings.isSelected)
        XCTAssertTrue(confirmation.exists)
        lock.tap()
        XCTAssertTrue(app.navigationBars["Locked"].waitForExistence(timeout: 10))
        XCTAssertFalse(confirmation.exists)
        XCTAssertFalse(app.buttons["Dismiss copy confirmation"].exists)
    }

    @MainActor
    func testLongCustomFieldAtAccessibilitySizeLeavesBothActionsAboveTheTabs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = Array(repeating: "Northwind", count: 8).joined(separator: "\n") + "\nReference"
        app.launchArguments = [
            "-rcUITestFixture", "-rcLongCopyTimer",
            "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityLarge.rawValue,
        ]
        app.launchEnvironment["RC_UI_TEST_FIELD_NAME"] = name
        app.launch()
        guard let note = boundVaultRow(named: "Fixture Note", in: app) else { return }
        note.cell.staticTexts["Fixture Note"].tap()
        let field = app.buttons[name]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let confirmation = app.otherElements["clipboardConfirmation"]
        for action in ["Dismiss copy confirmation", "Clear"] {
            XCTAssertTrue(field.isHittable)
            field.tap()
            assertConfirmation("\(name) copied", in: app, stacked: true)
            app.buttons[action].tap()
            XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    func testUntimedCopyHasDismissOnlyAndDisappears() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        copyNumber(in: app, timer: "-rcUntimedCopy")
        let confirmation = app.otherElements["clipboardConfirmation"]
        let snapshot = try confirmation.snapshot()
        var elements = snapshot.children
        var labels = Set<String>()
        var actions = [String]()
        while let element = elements.popLast() {
            if element.elementType == .staticText { labels.insert(element.label) }
            if element.elementType == .button { actions.append(element.label) }
            elements.append(contentsOf: element.children)
        }
        XCTAssertTrue(labels.contains("Card Number copied"))
        XCTAssertTrue(labels.contains("Copied to clipboard"))
        XCTAssertTrue(actions == ["Dismiss copy confirmation"])
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func copyNumber(in app: XCUIApplication, timer: String) {
        app.launchArguments = ["-rcUITestFixture", timer, "-generator.mode", "password"]
        app.launch()
        guard let card = boundVaultRow(named: "Fixture Card", in: app) else { return }
        card.cell.staticTexts["Fixture Card"].tap()
        let number = app.buttons["Number"]
        XCTAssertTrue(number.waitForExistence(timeout: 10))
        number.tap()
    }

    @MainActor
    private func assertConfirmation(_ message: String, in app: XCUIApplication, stacked: Bool = false) {
        let title = app.staticTexts[message]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let countdown = app.staticTexts.matching(
            NSPredicate(format: "label MATCHES %@", "Clipboard clears in [1-9][0-9]*s")
        ).element
        XCTAssertTrue(countdown.exists)
        let confirmation = app.otherElements.matching(identifier: "clipboardConfirmation").element
        XCTAssertTrue(confirmation.exists)
        let frame = confirmation.frame
        let bar = app.tabBars.element.frame
        XCTAssertFalse(frame.isEmpty)
        XCTAssertFalse(bar.isEmpty)
        XCTAssertTrue(app.frame.contains(frame))
        XCTAssertGreaterThanOrEqual(bar.minY - frame.maxY, 7)
        XCTAssertTrue(frame.contains(title.frame))
        XCTAssertTrue(frame.contains(countdown.frame))
        let clear = app.buttons["Clear"]
        let dismiss = app.buttons["Dismiss copy confirmation"]
        for action in [clear, dismiss] {
            XCTAssertTrue(action.isHittable)
            let bounds = action.frame
            XCTAssertGreaterThanOrEqual(bounds.width, 44)
            XCTAssertGreaterThanOrEqual(bounds.height, 44)
            XCTAssertTrue(frame.contains(bounds))
            if stacked {
                XCTAssertGreaterThanOrEqual(bounds.minY, countdown.frame.maxY)
            }
            XCTAssertGreaterThanOrEqual(bar.minY - bounds.maxY, 7)
        }
        XCTAssertFalse(clear.frame.intersects(dismiss.frame))
    }
}
