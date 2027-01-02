import UIKit
import XCTest

final class iOSGeneratorInsertionTests: XCTestCase {
    @MainActor
    func testEditorSavesTheFullRegeneratedPasswordWhenThePreviewOverflows() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-generator.mode", "password"]
        app.launch()
        let row = try XCTUnwrap(boundVaultRow(named: "Fixture Login", in: app))
        row.cell.tap()
        let edit = app.navigationBars["Fixture Login"].buttons["Edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        edit.tap()
        let generate = app.buttons["Generate Password"]
        XCTAssertTrue(generate.waitForExistence(timeout: 10))
        XCTAssertTrue(generate.isHittable)
        generate.tap()
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(app.navigationBars["Generator"].waitForExistence(timeout: 10))
        let slider = app.sliders["generatorLengthSlider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 10))
        slider.adjust(toNormalizedSliderPosition: 0.75)
        let length = try XCTUnwrap(Int(app.staticTexts["generatorLengthValue"].label))
        XCTAssertTrue((36...128).contains(length))
        let output = app.textViews["generatorOutput"]
        let original = try XCTUnwrap(output.value as? String)
        XCTAssertEqual(original.count, length)
        app.buttons["Regenerate"].tap()
        let generated = try XCTUnwrap(output.value as? String)
        XCTAssertTrue(original != generated)
        XCTAssertEqual(generated.count, length)
        let font = UIFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let width = (generated as NSString).size(withAttributes: [.font: font]).width
        XCTAssertGreaterThan(width, output.frame.width)
        XCTAssertEqual(output.frame.height, ceil(font.lineHeight), accuracy: 0.5)
        XCTAssertTrue(app.buttons["Copy Password"].isHittable)
        let insert = app.buttons["Use Password"]
        XCTAssertTrue(insert.isHittable)
        insert.tap()
        let save = app.navigationBars["Edit Item"].buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        let reveal = app.buttons["Reveal"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 10))
        let field = app.buttons["Password"]
        XCTAssertTrue(field.value as? String == "hidden")
        reveal.tap()
        XCTAssertTrue(app.buttons["Hide"].waitForExistence(timeout: 5))
        XCTAssertTrue(field.value as? String == generated)
    }
}
