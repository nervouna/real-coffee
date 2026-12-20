import XCTest

final class iOSGeneratorStableLayoutTests: XCTestCase {
    private var app: XCUIApplication!
    private var startedAt = Date()

    override func setUp() {
        startedAt = Date()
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
        let slider = app.sliders.matching(identifier: "generatorLengthSlider").firstMatch
        XCTAssertTrue(slider.exists || slider.waitForExistence(timeout: 10))
        return slider
    }

    private func lengthStepper() -> XCUIElement {
        let stepper = app.steppers.matching(identifier: "generatorLengthStepper").firstMatch
        XCTAssertTrue(stepper.exists || stepper.waitForExistence(timeout: 10))
        return stepper
    }

    @MainActor
    private struct PasswordLayout {
        let slider: CGRect
        let stepper: CGRect
        let label: String
        let header: CGFloat
        let outputs: [any XCUIElementSnapshot]

        init(_ app: XCUIApplication) throws {
            var pending = [try app.snapshot()]
            var elements = [XCUIElement.ElementType: [any XCUIElementSnapshot]]()
            while let element = pending.popLast() {
                elements[element.elementType, default: []].append(element)
                pending.append(contentsOf: element.children)
            }

            func single(_ type: XCUIElement.ElementType, _ name: String) throws -> any XCUIElementSnapshot {
                let matches = elements[type, default: []].filter {
                    $0.identifier == name || $0.label == name
                }
                XCTAssertEqual(matches.count, 1, name)
                return try XCTUnwrap(matches.first)
            }

            slider = try single(.slider, "generatorLengthSlider").frame
            let control = try single(.stepper, "generatorLengthStepper")
            stepper = control.frame
            label = control.label
            header = try single(.staticText, "Generated Output").frame.minY
            outputs = elements[.textView, default: []].filter { $0.identifier == "generatorOutput" }
            _ = try single(.button, "Regenerate")
        }

        var offsets: (slider: CGFloat, stepper: CGFloat, height: CGFloat) {
            (slider.minY - header, stepper.minY - header, slider.height)
        }

        func assertSingleOutput(length: Int) {
            XCTAssertEqual(outputs.count, 1)
            let value = outputs.first?.value as? String
            XCTAssertEqual(value?.count, length)
        }
    }

    @MainActor
    private func recordLengthPhase(_ phase: String) {
        let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
        XCTContext.runActivity(named: "Generator length \(phase) \(elapsed)ms") { _ in }
    }

    @MainActor
    private func setLength(_ target: Int, slider: XCUIElement, stepper: XCUIElement) throws -> PasswordLayout {
        let increasing = target == 128
        slider.adjust(toNormalizedSliderPosition: increasing ? 1 : 0)
        let button = stepper.buttons.element(boundBy: increasing ? 1 : 0)
        if increasing {
            recordLengthPhase("press")
            button.press(forDuration: 8)
            recordLengthPhase("measure")
        }
        var layout = try PasswordLayout(app)
        let length = try XCTUnwrap(Int(layout.label.filter(\.isNumber)))
        let validLength = (8...128).contains(length) ? length : nil
        let measured = try XCTUnwrap(validLength, "Unexpected generator length: \(length)")
        let taps = abs(target - measured)
        if taps > 0 {
            if increasing {
                recordLengthPhase("correct")
            }
            button.tap(withNumberOfTaps: taps, numberOfTouches: 1)
            layout = try PasswordLayout(app)
        }
        XCTAssertEqual(layout.label, "Length: \(target)")
        layout.assertSingleOutput(length: target)
        return layout
    }

    @MainActor
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() throws {
        recordLengthPhase("controls")
        let slider = lengthSlider()
        let stepper = lengthStepper()
        recordLengthPhase("minimum")
        let short = try setLength(8, slider: slider, stepper: stepper).offsets
        recordLengthPhase("capture-8")
        attachScreenshot("generator-length-8")

        recordLengthPhase("maximum")
        let long = try setLength(128, slider: slider, stepper: stepper).offsets
        recordLengthPhase("capture-128")
        attachScreenshot("generator-length-max")
        XCTAssertEqual(long.slider, short.slider, accuracy: 0.5)
        XCTAssertEqual(long.stepper, short.stepper, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5)

        let regenerate = app.buttons.matching(identifier: "Regenerate").firstMatch
        for attempt in 1...20 {
            if (attempt - 1).isMultiple(of: 5) {
                recordLengthPhase("regenerate-\(attempt)")
            }
            regenerate.tap()
            let after = try PasswordLayout(app).offsets
            XCTAssertEqual(after.slider, short.slider, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.stepper, short.stepper, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.height, short.height, accuracy: 0.5, "regeneration \(attempt)")
        }
        recordLengthPhase("complete")
    }

    @MainActor
    func testPassphraseControlsStayPutAcrossRegenerations() {
        let width = Int(app.frame.width)
        XCTContext.runActivity(named: "Generator width \(width) pt") { _ in
            XCTAssertGreaterThan(width, 0)
        }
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

    @MainActor
    func testSliderPositionHoldsWhileTheSliderIsDragged() throws {
        let slider = lengthSlider()
        let stepper = lengthStepper()
        let restY = try setLength(8, slider: slider, stepper: stepper).slider.minY
        var intermediateLengths = Set<Int>()
        for position in stride(from: 0.0, through: 1.0, by: 0.125) {
            slider.adjust(toNormalizedSliderPosition: CGFloat(position))
            let layout = try PasswordLayout(app)
            let length = try XCTUnwrap(Int(layout.label.filter(\.isNumber)))
            layout.assertSingleOutput(length: length)
            if position > 0 && position < 1 {
                intermediateLengths.insert(length)
            }
            XCTAssertEqual(layout.slider.minY, restY, accuracy: 0.5)
        }
        XCTAssertGreaterThan(intermediateLengths.count, 1)
    }
}
