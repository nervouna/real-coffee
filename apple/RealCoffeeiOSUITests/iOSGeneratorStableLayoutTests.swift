import XCTest

final class iOSGeneratorStableLayoutTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()
        let tab = app.tabBars.buttons["Generator"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20))
        tab.tap()
        let password = app.segmentedControls.buttons["Password"]
        XCTAssertTrue(password.waitForExistence(timeout: 10))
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
        XCTAssertTrue(slider.waitForExistence(timeout: 10))
        return slider
    }

    private func lengthStepper() -> XCUIElement {
        let stepper = app.steppers["generatorLengthStepper"]
        XCTAssertTrue(stepper.waitForExistence(timeout: 10))
        return stepper
    }

    private func setLength(_ target: Int) {
        let slider = lengthSlider()
        slider.adjust(toNormalizedSliderPosition: target <= 64 ? CGFloat(target - 8) / 56 : 1)
        let stepper = lengthStepper()
        while currentLength(stepper) < target {
            stepper.buttons.element(boundBy: 1).tap()
        }
        while currentLength(stepper) > target {
            stepper.buttons.element(boundBy: 0).tap()
        }
    }

    private func currentLength(_ stepper: XCUIElement) -> Int {
        Int(stepper.label.filter(\.isNumber)) ?? 0
    }

    private func offsetsBelowTheOutputHeader() -> (slider: CGFloat, stepper: CGFloat, height: CGFloat) {
        let header = app.staticTexts["Generated Output"].frame.minY
        let slider = lengthSlider().frame
        return (slider.minY - header, lengthStepper().frame.minY - header, slider.height)
    }

    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() {
        setLength(8)
        let short = offsetsBelowTheOutputHeader()
        attachScreenshot("generator-length-8")

        setLength(128)
        attachScreenshot("generator-length-max")
        let long = offsetsBelowTheOutputHeader()
        XCTAssertEqual(long.slider, short.slider, accuracy: 0.5)
        XCTAssertEqual(long.stepper, short.stepper, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5)

        let regenerate = app.buttons["Regenerate"]
        for attempt in 1...20 {
            regenerate.tap()
            let after = offsetsBelowTheOutputHeader()
            XCTAssertEqual(after.slider, short.slider, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.stepper, short.stepper, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.height, short.height, accuracy: 0.5, "regeneration \(attempt)")
        }
    }

    func testPassphraseControlsStayPutAcrossRegenerations() {
        app.segmentedControls.buttons["Passphrase"].tap()
        let words = app.steppers["generatorWordsStepper"]
        XCTAssertTrue(words.waitForExistence(timeout: 10))
        let header = app.staticTexts["Generated Output"].frame.minY
        let rest = words.frame.minY - header
        let regenerate = app.buttons["Regenerate"]
        for attempt in 1...20 {
            regenerate.tap()
            XCTAssertEqual(words.frame.minY - header, rest, accuracy: 0.5, "regeneration \(attempt)")
        }
    }

    func testSliderPositionHoldsWhileTheSliderIsDragged() {
        setLength(8)
        let slider = lengthSlider()
        let restY = slider.frame.minY
        for position in stride(from: 0.0, through: 1.0, by: 0.125) {
            slider.adjust(toNormalizedSliderPosition: CGFloat(position))
            XCTAssertEqual(slider.frame.minY, restY, accuracy: 0.5)
        }
    }
}
