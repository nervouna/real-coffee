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

    @MainActor
    private var lengthSlider: XCUIElement {
        app.sliders.matching(identifier: "generatorLengthSlider").firstMatch
    }

    @MainActor
    private var lengthStepper: XCUIElement {
        app.steppers.matching(identifier: "generatorLengthStepper").firstMatch
    }

    @MainActor
    private func lengthControls() throws -> PasswordLayout {
        let snapshot = try PasswordSnapshot(app)
        let hasSlider = !snapshot.sliders.isEmpty
        let hasStepper = !snapshot.steppers.isEmpty
        XCTAssertTrue(hasSlider || lengthSlider.waitForExistence(timeout: 10))
        XCTAssertTrue(hasStepper || lengthStepper.waitForExistence(timeout: 10))
        if hasSlider && hasStepper {
            return try PasswordLayout(snapshot)
        }
        return try PasswordLayout(app)
    }

    @MainActor
    private struct PasswordSnapshot {
        let frame: CGRect
        var sliders = [any XCUIElementSnapshot]()
        var steppers = [any XCUIElementSnapshot]()
        var headers = [any XCUIElementSnapshot]()
        var outputs = [any XCUIElementSnapshot]()
        var buttons = [any XCUIElementSnapshot]()

        private static func matches(_ element: any XCUIElementSnapshot, _ name: String) -> Bool {
            element.identifier == name || element.label == name
        }

        init(_ app: XCUIApplication) throws {
            let root = try app.snapshot()
            frame = root.frame
            var pending = root.children
            while let element = pending.popLast() {
                pending.append(contentsOf: element.children)
                switch element.elementType {
                case .slider where Self.matches(element, "generatorLengthSlider"):
                    sliders.append(element)
                case .stepper where Self.matches(element, "generatorLengthStepper"):
                    steppers.append(element)
                case .staticText where Self.matches(element, "Generated Output"):
                    headers.append(element)
                case .textView where element.identifier == "generatorOutput":
                    outputs.append(element)
                case .button where Self.matches(element, "Regenerate"):
                    buttons.append(element)
                default:
                    break
                }
            }
        }
    }

    @MainActor
    private struct PasswordLayout {
        let slider: CGRect
        let stepper: CGRect
        let label: String
        let header: CGFloat
        let outputCount: Int
        let output: String?
        let regenerate: CGRect
        let canRegenerate: Bool
        let appFrame: CGRect

        init(_ app: XCUIApplication) throws {
            try self.init(PasswordSnapshot(app))
        }

        init(_ snapshot: PasswordSnapshot) throws {
            func single(_ matches: [any XCUIElementSnapshot], _ name: String) throws -> any XCUIElementSnapshot {
                XCTAssertEqual(matches.count, 1, name)
                return try XCTUnwrap(matches.first)
            }

            appFrame = snapshot.frame
            slider = try single(snapshot.sliders, "generatorLengthSlider").frame
            let control = try single(snapshot.steppers, "generatorLengthStepper")
            stepper = control.frame
            label = control.label
            header = try single(snapshot.headers, "Generated Output").frame.minY
            outputCount = snapshot.outputs.count
            output = snapshot.outputs.first?.value as? String
            let button = try single(snapshot.buttons, "Regenerate")
            regenerate = button.frame
            canRegenerate = button.isEnabled
        }

        var offsets: (slider: CGFloat, stepper: CGFloat, height: CGFloat) {
            (slider.minY - header, stepper.minY - header, slider.height)
        }

        func assertSingleOutput(length: Int) {
            XCTAssertEqual(outputCount, 1)
            XCTAssertEqual(output?.count, length)
        }

        func measuredLength() throws -> Int {
            let length = try XCTUnwrap(Int(label.filter(\.isNumber)))
            let validLength = (8...128).contains(length) ? length : nil
            return try XCTUnwrap(validLength, "Unexpected generator length: \(length)")
        }

        private func coordinate(in app: XCUIApplication, x: CGFloat, y: CGFloat) -> XCUICoordinate {
            let offset = CGVector(
                dx: (x - appFrame.minX) / appFrame.width,
                dy: (y - appFrame.minY) / appFrame.height
            )
            return app.coordinate(withNormalizedOffset: offset)
        }

        func dragSlider(in app: XCUIApplication, increasing: Bool) throws {
            let range = 8...64
            let value = min(try measuredLength(), range.upperBound)
            let fraction = CGFloat(value - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
            let track = slider.insetBy(dx: slider.height / 2, dy: 0)
            XCTAssertFalse(track.isEmpty)
            XCTAssertTrue(appFrame.contains(slider))
            let thumbX = track.minX + fraction * track.width
            let edgeX = increasing ? slider.maxX : slider.minX
            let thumb = coordinate(in: app, x: thumbX, y: slider.midY)
            let edge = coordinate(in: app, x: edgeX, y: slider.midY)
            thumb.press(forDuration: 0.1, thenDragTo: edge, withVelocity: .fast, thenHoldForDuration: 0.1)
        }

        func tapRegenerate(in app: XCUIApplication) {
            XCTAssertTrue(canRegenerate)
            XCTAssertFalse(regenerate.isEmpty)
            XCTAssertTrue(appFrame.contains(regenerate))
            coordinate(in: app, x: regenerate.midX, y: regenerate.midY).tap()
        }
    }

    @MainActor
    private func recordPhase(_ phase: String) {
        let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
        XCTContext.runActivity(named: "Generator \(phase) \(elapsed)ms") { _ in }
    }

    @MainActor
    private func setLength(_ target: Int, from initial: PasswordLayout) throws -> PasswordLayout {
        let increasing = target == 128
        try initial.dragSlider(in: app, increasing: increasing)
        let button = lengthStepper.buttons.element(boundBy: increasing ? 1 : 0)
        if increasing {
            recordPhase("length press")
            button.press(forDuration: 8)
            recordPhase("length measure")
        }
        var layout = try PasswordLayout(app)
        let measured = try layout.measuredLength()
        let taps = abs(target - measured)
        if taps > 0 {
            if increasing {
                recordPhase("length correct")
            }
            for _ in 0..<taps {
                button.tap()
            }
            layout = try PasswordLayout(app)
        }
        XCTAssertEqual(layout.label, "Length: \(target)")
        layout.assertSingleOutput(length: target)
        return layout
    }

    @MainActor
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() throws {
        recordPhase("length controls")
        let controls = try lengthControls()
        recordPhase("length minimum")
        let minimum = try setLength(8, from: controls)
        let short = minimum.offsets
        recordPhase("length capture-8")
        attachScreenshot("generator-length-8")

        recordPhase("length maximum")
        var layout = try setLength(128, from: minimum)
        let long = layout.offsets
        recordPhase("length capture-128")
        attachScreenshot("generator-length-max")
        XCTAssertEqual(long.slider, short.slider, accuracy: 0.5)
        XCTAssertEqual(long.stepper, short.stepper, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5)

        for attempt in 1...20 {
            if (attempt - 1).isMultiple(of: 5) {
                recordPhase("length regenerate-\(attempt)")
            }
            let previous = layout.output
            layout.tapRegenerate(in: app)
            layout = try PasswordLayout(app)
            layout.assertSingleOutput(length: 128)
            let changed = layout.output != previous
            XCTAssertTrue(changed, "regeneration \(attempt)")
            let after = layout.offsets
            XCTAssertEqual(after.slider, short.slider, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.stepper, short.stepper, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.height, short.height, accuracy: 0.5, "regeneration \(attempt)")
        }
        recordPhase("length complete")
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
        recordPhase("slider controls")
        let controls = try lengthControls()
        let restY = try setLength(8, from: controls).slider.minY
        let slider = lengthSlider
        var intermediateLengths = Set<Int>()
        let positions = stride(from: 0.0, through: 1.0, by: 0.125)
        for (index, position) in positions.enumerated() {
            if index.isMultiple(of: 4) {
                recordPhase("slider drag-\(index)")
            }
            slider.adjust(toNormalizedSliderPosition: CGFloat(position))
            let layout = try PasswordLayout(app)
            let length = try layout.measuredLength()
            layout.assertSingleOutput(length: length)
            if position > 0 && position < 1 {
                intermediateLengths.insert(length)
            }
            XCTAssertEqual(layout.slider.minY, restY, accuracy: 0.5)
        }
        XCTAssertGreaterThan(intermediateLengths.count, 1)
        recordPhase("slider complete")
    }
}
