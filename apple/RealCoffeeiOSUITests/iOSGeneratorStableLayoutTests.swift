import XCTest

final class iOSGeneratorStableLayoutTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()
        let tab = app.tabBars.buttons["Generator"]
        XCTAssertTrue(tab.exists || tab.waitForExistence(timeout: 20))
        tab.tap()
        let password = app.segmentedControls.buttons["Password"]
        XCTAssertTrue(password.exists || password.waitForExistence(timeout: 10))
        password.tap()
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func lengthSlider() -> XCUIElement {
        let slider = app.sliders["generatorLengthSlider"]
        XCTAssertTrue(slider.exists || slider.waitForExistence(timeout: 10))
        return slider
    }

    private func lengthStepper() -> XCUIElement {
        let stepper = app.steppers["generatorLengthStepper"]
        XCTAssertTrue(stepper.exists || stepper.waitForExistence(timeout: 10))
        return stepper
    }

    private func setLength(_ target: Int, slider: XCUIElement, stepper: XCUIElement) throws {
        let increasing = target == 128
        slider.adjust(toNormalizedSliderPosition: increasing ? 1 : 0)
        let button = stepper.buttons.element(boundBy: increasing ? 1 : 0)
        if increasing {
            button.press(forDuration: 8)
        }
        let length = try XCTUnwrap(Int(stepper.label.filter(\.isNumber)))
        guard (8...128).contains(length) else {
            return XCTFail("Unexpected generator length: \(length)")
        }
        for _ in stride(from: length, to: target, by: increasing ? 1 : -1) {
            button.tap()
        }
        XCTAssertEqual(stepper.label, "Length: \(target)")
        assertSingleOutput(length: target)
    }

    private func offsetsBelowTheOutputHeader(
        slider: XCUIElement,
        stepper: XCUIElement
    ) -> (slider: CGFloat, stepper: CGFloat, height: CGFloat) {
        let header = app.staticTexts["Generated Output"].frame.minY
        let sliderFrame = slider.frame
        return (sliderFrame.minY - header, stepper.frame.minY - header, sliderFrame.height)
    }

    private func assertSingleOutput(length: Int) {
        let outputs = app.textViews.matching(identifier: "generatorOutput")
        XCTAssertEqual(outputs.count, 1)
        let value = outputs.firstMatch.value as? String
        XCTAssertEqual(value?.count, length)
    }

    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() throws {
        let slider = lengthSlider()
        let stepper = lengthStepper()
        try setLength(8, slider: slider, stepper: stepper)
        let short = offsetsBelowTheOutputHeader(slider: slider, stepper: stepper)
        attachScreenshot("generator-length-8")

        try setLength(128, slider: slider, stepper: stepper)
        attachScreenshot("generator-length-max")
        let long = offsetsBelowTheOutputHeader(slider: slider, stepper: stepper)
        XCTAssertEqual(long.slider, short.slider, accuracy: 0.5)
        XCTAssertEqual(long.stepper, short.stepper, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5)

        let regenerate = app.buttons["Regenerate"]
        for attempt in 1...20 {
            regenerate.tap()
            let after = offsetsBelowTheOutputHeader(slider: slider, stepper: stepper)
            XCTAssertEqual(after.slider, short.slider, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.stepper, short.stepper, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.height, short.height, accuracy: 0.5, "regeneration \(attempt)")
        }
    }

    func testPassphraseControlsStayPutAcrossRegenerations() {
        app.segmentedControls.buttons["Passphrase"].tap()
        let words = app.steppers["generatorWordsStepper"]
        XCTAssertTrue(words.exists || words.waitForExistence(timeout: 10))
        let header = app.staticTexts["Generated Output"].frame.minY
        let rest = words.frame.minY - header
        let regenerate = app.buttons["Regenerate"]
        for attempt in 1...20 {
            regenerate.tap()
            XCTAssertEqual(words.frame.minY - header, rest, accuracy: 0.5, "regeneration \(attempt)")
        }
    }

    func testSliderPositionHoldsWhileTheSliderIsDragged() throws {
        let slider = lengthSlider()
        let stepper = lengthStepper()
        try setLength(8, slider: slider, stepper: stepper)
        var intermediateLengths = Set<Int>()
        let restY = slider.frame.minY
        for position in stride(from: 0.0, through: 1.0, by: 0.125) {
            slider.adjust(toNormalizedSliderPosition: CGFloat(position))
            let length = try XCTUnwrap(Int(stepper.label.filter(\.isNumber)))
            assertSingleOutput(length: length)
            if position > 0 && position < 1 {
                intermediateLengths.insert(length)
            }
            XCTAssertEqual(slider.frame.minY, restY, accuracy: 0.5)
        }
        XCTAssertGreaterThan(intermediateLengths.count, 1)
    }
}
