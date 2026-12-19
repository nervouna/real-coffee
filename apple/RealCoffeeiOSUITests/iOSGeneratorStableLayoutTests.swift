import XCTest

final class iOSGeneratorStableLayoutTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-generator.separator", "_"]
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

    private func dragToEndpoint(
        _ slider: XCUIElement,
        readout: XCUIElement,
        in range: ClosedRange<Int>,
        target: Int
    ) {
        guard let current = Int(readout.label), range.contains(current) else {
            XCTFail("Expected a numeric readout in the slider range")
            return
        }
        let fraction = CGFloat(current - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
        let frame = slider.frame
        let inset = frame.height / 2
        let thumbX = inset + fraction * (frame.width - 2 * inset)
        let endX = target == range.lowerBound ? -inset : frame.width + inset
        let start = slider.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        let thumb = start.withOffset(CGVector(dx: thumbX, dy: 0))
        let end = start.withOffset(CGVector(dx: endX, dy: 0))
        thumb.press(forDuration: 0.25, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.5)
        XCTAssertEqual(readout.label, String(target))
    }

    private func setLength(_ target: Int, slider: XCUIElement) {
        let readout = app.staticTexts["generatorLengthValue"]
        dragToEndpoint(slider, readout: readout, in: 8...128, target: target)
        XCTAssertEqual(singleOutput()?.count, target)
    }

    private func setWordCount(_ target: Int, slider: XCUIElement) {
        let readout = app.staticTexts["generatorWordsValue"]
        dragToEndpoint(slider, readout: readout, in: 3...20, target: target)
        XCTAssertEqual(singleOutput()?.split(separator: "_").count, target)
    }

    private func offsetsBelowTheOutputHeader(
        slider: XCUIElement
    ) -> (slider: CGFloat, number: CGFloat, height: CGFloat) {
        let header = app.staticTexts["Generated Output"].frame.minY
        let sliderFrame = slider.frame
        let number = app.staticTexts["generatorLengthValue"].frame
        return (sliderFrame.minY - header, number.minY - header, sliderFrame.height)
    }

    private func singleOutput() -> String? {
        let outputs = app.textViews.matching(identifier: "generatorOutput")
        XCTAssertEqual(outputs.count, 1)
        return outputs.firstMatch.value as? String
    }

    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() {
        let slider = lengthSlider()
        setLength(8, slider: slider)
        let short = offsetsBelowTheOutputHeader(slider: slider)
        attachScreenshot("generator-length-8")

        setLength(128, slider: slider)
        attachScreenshot("generator-length-max")
        let long = offsetsBelowTheOutputHeader(slider: slider)
        XCTAssertEqual(long.slider, short.slider, accuracy: 0.5)
        XCTAssertEqual(long.number, short.number, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5)

        let regenerate = app.buttons["Regenerate"]
        for attempt in 1...20 {
            regenerate.tap()
            let after = offsetsBelowTheOutputHeader(slider: slider)
            XCTAssertEqual(after.slider, short.slider, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.number, short.number, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.height, short.height, accuracy: 0.5, "regeneration \(attempt)")
        }
    }

    func testPassphraseControlsStayPutAcrossRegenerations() {
        app.segmentedControls.buttons["Passphrase"].tap()
        let words = app.sliders["generatorWordsSlider"]
        XCTAssertTrue(words.exists || words.waitForExistence(timeout: 10))
        let header = app.staticTexts["Generated Output"].frame.minY
        let rest = words.frame.minY - header
        setWordCount(3, slider: words)
        XCTAssertEqual(words.frame.minY - header, rest, accuracy: 0.5)
        setWordCount(20, slider: words)
        XCTAssertEqual(words.frame.minY - header, rest, accuracy: 0.5)
        attachScreenshot("generator-passphrase-max")
        let regenerate = app.buttons["Regenerate"]
        for attempt in 1...20 {
            regenerate.tap()
            XCTAssertEqual(words.frame.minY - header, rest, accuracy: 0.5, "regeneration \(attempt)")
        }
    }

    func testSliderPositionHoldsWhileTheSliderIsDragged() {
        let slider = lengthSlider()
        setLength(8, slider: slider)
        let restY = slider.frame.minY
        for position in stride(from: 0.0, through: 1.0, by: 0.125) {
            slider.adjust(toNormalizedSliderPosition: CGFloat(position))
            XCTAssertEqual(slider.frame.minY, restY, accuracy: 0.5)
        }
    }

    func testOutputAndActionsStayPinnedAboveOptions() {
        let output = app.textViews["generatorOutput"]
        let regenerate = app.buttons["Regenerate"]
        let copy = app.buttons["Copy Password"]
        XCTAssertEqual(app.steppers.count, 4)
        XCTAssertEqual(app.sliders.count, 1)
        XCTAssertTrue(app.switches["Exclude ambiguous (0, O, 1, l, I)"].isHittable)
        let outputY = output.frame.minY
        let regenerateY = regenerate.frame.minY
        let copyY = copy.frame.minY
        app.steppers.firstMatch.swipeUp()
        XCTAssertEqual(output.frame.minY, outputY, accuracy: 0.5)
        XCTAssertEqual(regenerate.frame.minY, regenerateY, accuracy: 0.5)
        XCTAssertEqual(copy.frame.minY, copyY, accuracy: 0.5)
    }
}
