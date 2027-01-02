import UIKit
import XCTest

final class iOSGeneratorStableLayoutTests: XCTestCase {
    @MainActor private static var sessionPrepared = false
    private var app: XCUIApplication!
    private var startedAt: TimeInterval = 0
    private var tapSeconds: TimeInterval = 0
    private var snapshotSeconds: TimeInterval = 0

    override class func setUp() {
        super.setUp()
        let prepare = {
            MainActor.assumeIsolated { Self.prepareSession() }
        }
        if Thread.isMainThread {
            prepare()
        } else {
            DispatchQueue.main.sync(execute: prepare)
        }
    }

    @MainActor
    private static func prepareSession() {
        sessionPrepared = false
        let clock = ProcessInfo.processInfo

        func completes(by deadline: TimeInterval, _ check: (TimeInterval) -> Bool) -> Bool {
            let remaining = deadline - clock.systemUptime
            guard remaining > 0 else { return false }
            return check(remaining) && clock.systemUptime <= deadline
        }

        let readyBy = clock.systemUptime + 60
        let fixture = XCUIApplication()
        fixture.launchArguments = ["-rcUITestFixture"]
        fixture.launch()
        let foreground = completes(by: readyBy) { fixture.wait(for: .runningForeground, timeout: $0) }
        let ready = foreground && completes(by: readyBy) { remaining in
            let tab = fixture.tabBars.buttons.matching(identifier: "Generator").firstMatch
            return tab.waitForExistence(timeout: remaining) && fixture.state == .runningForeground
        }

        let stoppedBy = clock.systemUptime + 30
        fixture.terminate()
        let stopped = completes(by: stoppedBy) { fixture.wait(for: .notRunning, timeout: $0) }
        sessionPrepared = ready && stopped
    }

    @MainActor
    private func boundButton(_ query: XCUIElementQuery, timeout: TimeInterval? = nil) throws -> XCUIElement {
        let buttons = query.allElementsBoundByAccessibilityElement
        if buttons.isEmpty, let timeout {
            let button = query.element
            XCTAssertTrue(button.waitForExistence(timeout: timeout))
            return button
        }
        XCTAssertEqual(buttons.count, 1)
        return try XCTUnwrap(buttons.first)
    }

    @MainActor
    private func launchGenerator(_ phase: String) throws {
        startedAt = ProcessInfo.processInfo.systemUptime
        continueAfterFailure = false
        XCTAssertTrue(Self.sessionPrepared, "Generator fixture preparation failed")
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture", "-generator.separator", "_"]
        app.launch()
        recordPhase(phase, checkpoint: "launched")
        let tab = try boundButton(app.tabBars.buttons.matching(identifier: "Generator"), timeout: 20)
        recordPhase(phase, checkpoint: "tab found")
        tab.tap()
        recordPhase(phase, checkpoint: "tab tapped")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(app.navigationBars["Generator"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.state, .runningForeground)
    }

    private enum Gesture: String {
        case edgeDrag = "edge-drag"
        case wideDrag = "wide-drag"
        case adjustMinimum = "adjust-minimum"
        case adjustMaximum = "adjust-maximum"
    }

    private enum EndpointCase: String {
        case length, passphrase, slider

        var setting: Setting { self == .passphrase ? .words : .length }

        func firstGesture(to target: Int) -> Gesture {
            self == .slider && target == setting.range.lowerBound ? .adjustMinimum : .edgeDrag
        }

        func dragVelocity(for gesture: Gesture, to target: Int) -> XCUIGestureVelocity {
            guard gesture == .wideDrag else { return .fast }
            let lengthMaximum = self == .length && target == setting.range.upperBound
            return self == .slider || lengthMaximum ? .slow : .fast
        }
    }

    private enum Setting: String {
        case length = "Length"
        case words = "Words"

        var range: ClosedRange<Int> {
            switch self {
            case .length: return 8...128
            case .words: return 3...20
            }
        }

        func correction(from initial: Int, measured: Int, to target: Int) -> Gesture? {
            guard measured != target else { return nil }
            guard target == range.upperBound else { return .wideDrag }
            if self == .length && measured != initial { return .wideDrag }
            return .adjustMaximum
        }

        var slider: String { "generator\(rawValue)Slider" }
        var number: String { "generator\(rawValue)Value" }
    }

    @MainActor
    private func selectPasswordMode() throws -> GeneratorSnapshot {
        let snapshot = try GeneratorSnapshot(app)
        let width = Int(snapshot.frame.width)
        XCTContext.runActivity(named: "Generator width \(width) pt") { _ in
            XCTAssertGreaterThan(width, 0)
        }
        let password = app.segmentedControls.buttons["Password"]
        if snapshot.passwordSegments.isEmpty {
            XCTAssertTrue(password.exists || password.waitForExistence(timeout: 10))
            if password.isSelected {
                return try GeneratorSnapshot(app)
            }
        } else if try snapshot.single(snapshot.passwordSegments, "Password").isSelected {
            return snapshot
        }
        password.tap()
        return try GeneratorSnapshot(app)
    }

    @MainActor
    private func controls(_ setting: Setting) throws -> SliderLayout {
        var snapshot = try selectPasswordMode()
        if setting == .words {
            app.segmentedControls.buttons["Passphrase"].tap()
            snapshot = try GeneratorSnapshot(app)
        }
        if snapshot.sliders.isEmpty || snapshot.numbers.isEmpty {
            XCTAssertTrue(app.sliders[setting.slider].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts[setting.number].waitForExistence(timeout: 10))
            snapshot = try GeneratorSnapshot(app)
        }
        return try SliderLayout(snapshot, setting: setting)
    }

    @MainActor
    private struct GeneratorSnapshot {
        let frame: CGRect
        var passwordSegments = [any XCUIElementSnapshot]()
        var sliders = [any XCUIElementSnapshot]()
        var numbers = [any XCUIElementSnapshot]()
        var obsoleteLabels = [any XCUIElementSnapshot]()
        var strengths = [any XCUIElementSnapshot]()
        var copies = [any XCUIElementSnapshot]()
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
                let children = element.children
                pending.append(contentsOf: children)
                switch element.elementType {
                case .segmentedControl:
                    for child in children where child.elementType == .button && Self.matches(child, "Password") {
                        passwordSegments.append(child)
                    }
                case .slider:
                    sliders.append(element)
                case .staticText where element.identifier == Setting.length.number || element.identifier == Setting.words.number:
                    numbers.append(element)
                case .staticText where Self.matches(element, "Generated Output") || element.label.hasSuffix(" characters"):
                    obsoleteLabels.append(element)
                case .staticText where ["Very Weak", "Weak", "Fair", "Strong", "Very Strong"].contains(element.label):
                    strengths.append(element)
                case .button where Self.matches(element, "Copy Password") || Self.matches(element, "Copy Passphrase"):
                    copies.append(element)
                case .textView where element.identifier == "generatorOutput":
                    outputs.append(element)
                case .button where Self.matches(element, "Regenerate"):
                    buttons.append(element)
                default:
                    break
                }
            }
        }

        func single(_ matches: [any XCUIElementSnapshot], _ name: String) throws -> any XCUIElementSnapshot {
            XCTAssertEqual(matches.count, 1, name)
            return try XCTUnwrap(matches.first)
        }
    }

    @MainActor
    private struct GeneratedOutput {
        let appFrame: CGRect
        let frame: CGRect
        let copyButton: any XCUIElementSnapshot
        let value: String
        let regenerateButton: any XCUIElementSnapshot

        init(_ snapshot: GeneratorSnapshot) throws {
            appFrame = snapshot.frame
            XCTAssertTrue(snapshot.obsoleteLabels.isEmpty)
            let output = try snapshot.single(snapshot.outputs, "generatorOutput")
            frame = output.frame
            value = try XCTUnwrap(output.value as? String)
            regenerateButton = try snapshot.single(snapshot.buttons, "Regenerate")
            copyButton = try snapshot.single(snapshot.copies, "Copy")
            let badge = try snapshot.single(snapshot.strengths, "Strength")
            XCTAssertFalse(frame.isEmpty)
            XCTAssertTrue(appFrame.contains(frame))
            for control in [regenerateButton, copyButton, badge] {
                XCTAssertFalse(control.frame.isEmpty)
                XCTAssertTrue(appFrame.contains(control.frame))
                XCTAssertGreaterThanOrEqual(control.frame.minY, frame.maxY)
            }
            XCTAssertLessThanOrEqual(badge.frame.maxX, regenerateButton.frame.minX)
            XCTAssertLessThanOrEqual(regenerateButton.frame.maxX, copyButton.frame.minX)
            XCTAssertEqual(copyButton.frame.width, 44, accuracy: 0.5)
            XCTAssertTrue(copyButton.isEnabled)
        }

        func coordinateOffset(x: CGFloat, y: CGFloat) -> CGVector {
            CGVector(
                dx: (x - appFrame.minX) / appFrame.width,
                dy: (y - appFrame.minY) / appFrame.height
            )
        }
    }

    @MainActor
    private func regenerate(_ button: XCUIElement, from output: GeneratedOutput) throws -> GeneratorSnapshot {
        let expected = output.regenerateButton
        XCTAssertTrue(expected.isEnabled)
        XCTAssertFalse(expected.frame.isEmpty)
        XCTAssertTrue(output.appFrame.contains(expected.frame))
        return try autoreleasepool {
            let current = try XCTUnwrap(try? button.snapshot())
            XCTAssertEqual(current.elementType, .button)
            XCTAssertTrue(current.identifier == expected.identifier)
            XCTAssertTrue(current.label == expected.label)
            XCTAssertTrue(current.frame == expected.frame)
            XCTAssertTrue(current.isEnabled)
            XCTAssertTrue(button.isHittable)
            let start = ProcessInfo.processInfo.systemUptime
            button.tap()
            let tapped = ProcessInfo.processInfo.systemUptime
            tapSeconds += tapped - start
            let snapshot = try GeneratorSnapshot(app)
            snapshotSeconds += ProcessInfo.processInfo.systemUptime - tapped
            return snapshot
        }
    }

    @MainActor
    private struct SliderLayout {
        let setting: Setting
        let slider: CGRect
        let number: CGRect
        let value: Int
        let output: GeneratedOutput

        init(_ snapshot: GeneratorSnapshot, setting: Setting) throws {
            self.setting = setting
            let control = try snapshot.single(snapshot.sliders, setting.slider)
            let readout = try snapshot.single(snapshot.numbers, setting.number)
            XCTAssertEqual(control.identifier, setting.slider)
            XCTAssertEqual(readout.identifier, setting.number)
            slider = control.frame
            number = readout.frame
            let measured = try XCTUnwrap(Int(readout.label))
            XCTAssertTrue(setting.range.contains(measured))
            XCTAssertEqual(readout.label, String(measured))
            value = measured
            output = try GeneratedOutput(snapshot)
            switch setting {
            case .length:
                XCTAssertEqual(output.value.count, measured)
                XCTAssertEqual(output.copyButton.label, "Copy Password")
                let font = UIFont.monospacedSystemFont(ofSize: 20, weight: .regular)
                XCTAssertEqual(output.frame.height, ceil(font.lineHeight), accuracy: 0.5)
            case .words:
                XCTAssertEqual(output.copyButton.label, "Copy Passphrase")
                XCTAssertEqual(output.value.split(separator: "_").count, measured)
            }
        }

        var offsets: (slider: CGFloat, number: CGFloat, height: CGFloat) {
            (slider.minY - output.frame.minY, number.minY - output.frame.minY, slider.height)
        }

        func assertPinned(to original: SliderLayout) {
            XCTAssertEqual(output.frame, original.output.frame)
            XCTAssertEqual(output.regenerateButton.frame, original.output.regenerateButton.frame)
            XCTAssertEqual(output.copyButton.frame, original.output.copyButton.frame)
            XCTAssertEqual(slider.minY, original.slider.minY, accuracy: 0.5)
            XCTAssertEqual(number.minY, original.number.minY, accuracy: 0.5)
        }

        func moveSlider(in app: XCUIApplication, to target: Int, gesture: Gesture, scenario: EndpointCase) {
            let range = setting.range
            XCTAssertTrue(target == range.lowerBound || target == range.upperBound)
            let track = slider.insetBy(dx: slider.height / 2, dy: 0)
            XCTAssertFalse(track.isEmpty)
            XCTAssertTrue(output.appFrame.contains(slider))
            switch gesture {
            case .adjustMinimum, .adjustMaximum:
                let control = app.sliders.matching(identifier: setting.slider).element
                control.adjust(toNormalizedSliderPosition: gesture == .adjustMinimum ? 0 : 1)
                return
            case .edgeDrag, .wideDrag:
                break
            }
            let fraction = CGFloat(value - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
            let thumbX = track.minX + fraction * track.width
            let bounds = gesture == .wideDrag ? output.appFrame.insetBy(dx: slider.height / 2, dy: 0) : slider
            let edgeX = target == range.upperBound ? bounds.maxX : bounds.minX
            let thumb = app.coordinate(withNormalizedOffset: output.coordinateOffset(x: thumbX, y: slider.midY))
            let edge = thumb.withOffset(CGVector(dx: edgeX - thumbX, dy: 0))
            let velocity = scenario.dragVelocity(for: gesture, to: target)
            thumb.press(forDuration: 0.1, thenDragTo: edge, withVelocity: velocity, thenHoldForDuration: 0.1)
        }
    }

    @MainActor
    private func recordPhase(_ phase: String, checkpoint: String? = nil) {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        var name = "Generator \(phase) \(elapsed)ms"
        if let checkpoint {
            name += " \(checkpoint)"
        }
        if tapSeconds > 0 {
            name += " taps \(Int(tapSeconds * 1000))ms snapshots \(Int(snapshotSeconds * 1000))ms"
        }
        XCTContext.runActivity(named: name) { _ in }
    }

    @MainActor
    private func setEndpoint(_ target: Int, from initial: SliderLayout, scenario: EndpointCase) throws -> SliderLayout {
        XCTAssertEqual(initial.setting, scenario.setting)
        let phase = scenario.rawValue
        func recordMovement(_ gesture: Gesture, from before: Int, to after: Int) {
            let endpoint = target == initial.setting.range.upperBound ? "maximum" : "minimum"
            let movement = before == after ? "unchanged" : "moved"
            let result = after == target ? "exact" : "missed"
            let title = "Generator \(phase) \(endpoint) \(gesture.rawValue) \(movement) \(result)"
            XCTContext.runActivity(named: title) { _ in }
        }

        let first = scenario.firstGesture(to: target)
        initial.moveSlider(in: app, to: target, gesture: first, scenario: scenario)
        recordPhase("\(phase) measure")
        var layout = try SliderLayout(GeneratorSnapshot(app), setting: initial.setting)
        recordMovement(first, from: initial.value, to: layout.value)
        if let correction = initial.setting.correction(from: initial.value, measured: layout.value, to: target) {
            recordPhase("\(phase) correct")
            let before = layout.value
            layout.moveSlider(in: app, to: target, gesture: correction, scenario: scenario)
            recordPhase("\(phase) remeasure")
            layout = try SliderLayout(GeneratorSnapshot(app), setting: initial.setting)
            recordMovement(correction, from: before, to: layout.value)
        } else {
            recordPhase("\(phase) no-correction")
        }
        XCTAssertEqual(layout.value, target)
        return layout
    }

    @MainActor
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() throws {
        XCTContext.runActivity(named: "Synthetic endpoint correction routing") { _ in
            XCTAssertEqual(EndpointCase.length.firstGesture(to: 8), .edgeDrag)
            XCTAssertEqual(EndpointCase.length.firstGesture(to: 128), .edgeDrag)
            XCTAssertEqual(EndpointCase.passphrase.firstGesture(to: 3), .edgeDrag)
            XCTAssertEqual(EndpointCase.passphrase.firstGesture(to: 20), .edgeDrag)
            for scenario in [EndpointCase.length, .passphrase] {
                let setting = scenario.setting
                let minimum = setting.range.lowerBound
                let maximum = setting.range.upperBound
                XCTAssertEqual(scenario.dragVelocity(for: .edgeDrag, to: minimum), .fast)
                XCTAssertEqual(scenario.dragVelocity(for: .edgeDrag, to: maximum), .fast)
                XCTAssertEqual(scenario.dragVelocity(for: .wideDrag, to: minimum), .fast)
                XCTAssertNil(setting.correction(from: minimum, measured: minimum, to: minimum))
                XCTAssertNil(setting.correction(from: maximum, measured: maximum, to: maximum))
                XCTAssertNil(setting.correction(from: minimum, measured: maximum, to: maximum))
                XCTAssertEqual(setting.correction(from: maximum, measured: minimum + 1, to: minimum), .wideDrag)
                XCTAssertEqual(setting.correction(from: minimum + 1, measured: minimum + 1, to: minimum), .wideDrag)
                XCTAssertEqual(setting.correction(from: minimum, measured: minimum, to: maximum), .adjustMaximum)
                let near = maximum - 1
                XCTAssertEqual(setting.correction(from: near, measured: near, to: maximum), .adjustMaximum)
            }
            XCTAssertEqual(Setting.length.correction(from: 8, measured: 9, to: 128), .wideDrag)
            XCTAssertEqual(Setting.length.correction(from: 8, measured: 127, to: 128), .wideDrag)
            XCTAssertEqual(EndpointCase.length.dragVelocity(for: .wideDrag, to: 128), .slow)
            XCTAssertEqual(Setting.words.correction(from: 3, measured: 19, to: 20), .adjustMaximum)
            XCTAssertEqual(EndpointCase.passphrase.dragVelocity(for: .wideDrag, to: 20), .fast)
        }
        try launchGenerator("length controls")
        let initial = try controls(.length)
        recordPhase("length minimum")
        let minimum = try setEndpoint(8, from: initial, scenario: .length)
        minimum.assertPinned(to: initial)
        let short = minimum.offsets

        recordPhase("length maximum")
        var layout = try setEndpoint(128, from: minimum, scenario: .length)
        layout.assertPinned(to: minimum)
        let long = layout.offsets
        XCTAssertEqual(long.slider, short.slider, accuracy: 0.5)
        XCTAssertEqual(long.number, short.number, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5)

        let button = try boundButton(app.buttons.matching(identifier: "Regenerate"))
        for attempt in 1...20 {
            recordPhase("length regenerate-\(attempt)")
            let previous = layout.output.value
            let snapshot = try regenerate(button, from: layout.output)
            layout = try SliderLayout(snapshot, setting: .length)
            XCTAssertEqual(layout.value, 128)
            layout.assertPinned(to: minimum)
            let changed = layout.output.value != previous
            XCTAssertTrue(changed, "regeneration \(attempt)")
            let after = layout.offsets
            XCTAssertEqual(after.slider, short.slider, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.number, short.number, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.height, short.height, accuracy: 0.5, "regeneration \(attempt)")
        }
        recordPhase("length complete")
    }

    @MainActor
    func testPassphraseControlsStayPutAcrossRegenerations() throws {
        try launchGenerator("passphrase controls")
        let initial = try controls(.words)
        let header = initial.output.frame.minY
        let rest = initial.slider.minY - header
        let minimum = try setEndpoint(3, from: initial, scenario: .passphrase)
        minimum.assertPinned(to: initial)
        XCTAssertEqual(minimum.slider.minY - header, rest, accuracy: 0.5)
        var layout = try setEndpoint(20, from: minimum, scenario: .passphrase)
        layout.assertPinned(to: initial)
        XCTAssertEqual(layout.slider.minY - header, rest, accuracy: 0.5)
        let button = try boundButton(app.buttons.matching(identifier: "Regenerate"))
        for attempt in 1...20 {
            recordPhase("passphrase regenerate-\(attempt)")
            let previous = layout.output.value
            let snapshot = try regenerate(button, from: layout.output)
            layout = try SliderLayout(snapshot, setting: .words)
            XCTAssertEqual(layout.value, 20)
            layout.assertPinned(to: initial)
            let changed = layout.output.value != previous
            XCTAssertTrue(changed, "regeneration \(attempt)")
            let after = layout.slider.minY - header
            XCTAssertEqual(after, rest, accuracy: 0.5, "regeneration \(attempt)")
        }
        recordPhase("passphrase complete")
    }

    @MainActor
    func testSliderPositionHoldsWhileTheSliderIsDragged() throws {
        XCTContext.runActivity(named: "Synthetic sweep minimum routing") { _ in
            let sweep = EndpointCase.slider
            XCTAssertEqual(sweep.setting, .length)
            XCTAssertEqual(sweep.firstGesture(to: 8), .adjustMinimum)
            XCTAssertNil(sweep.setting.correction(from: 8, measured: 8, to: 8))
            XCTAssertNil(sweep.setting.correction(from: 128, measured: 8, to: 8))
            XCTAssertEqual(sweep.setting.correction(from: 128, measured: 9, to: 8), .wideDrag)
            XCTAssertEqual(sweep.setting.correction(from: 128, measured: 128, to: 8), .wideDrag)
            XCTAssertEqual(sweep.dragVelocity(for: .wideDrag, to: 8), .slow)
            XCTAssertEqual(sweep.firstGesture(to: 128), .edgeDrag)
            XCTAssertEqual(sweep.dragVelocity(for: .edgeDrag, to: 128), .fast)
        }
        try launchGenerator("slider controls")
        recordPhase("slider discover")
        let initial = try controls(.length)
        recordPhase("slider initial-adjustment")
        let minimum = try setEndpoint(8, from: initial, scenario: .slider)
        minimum.assertPinned(to: initial)
        let restY = minimum.slider.minY
        recordPhase("slider minimum-ready")
        let slider = app.sliders[Setting.length.slider]
        var intermediateLengths = Set<Int>()
        let positions = stride(from: 0.0, through: 1.0, by: 0.125)
        for (index, position) in positions.enumerated() {
            if index.isMultiple(of: 4) {
                recordPhase("slider drag-\(index)")
            }
            slider.adjust(toNormalizedSliderPosition: CGFloat(position))
            let layout = try SliderLayout(GeneratorSnapshot(app), setting: .length)
            if position > 0 && position < 1 {
                intermediateLengths.insert(layout.value)
            }
            layout.assertPinned(to: minimum)
            XCTAssertEqual(layout.slider.minY, restY, accuracy: 0.5)
        }
        XCTAssertGreaterThan(intermediateLengths.count, 1)
        recordPhase("slider complete")
    }

    @MainActor
    func testOutputAndActionsStayPinnedAboveOptions() throws {
        try launchGenerator("pinned controls")
        _ = try controls(.length)
        XCTAssertTrue(app.navigationBars["Generator"].exists)
        XCTAssertTrue(app.tabBars.buttons["Generator"].isSelected)
        XCTAssertEqual(app.steppers.count, 4)
        XCTAssertEqual(app.sliders.count, 1)
        XCTAssertTrue(app.switches["Exclude ambiguous"].isHittable)
        for title in ["Uppercase", "Lowercase", "Digits", "Symbols"] {
            let control = app.steppers["generator\(title)Stepper"]
            XCTAssertEqual(control.label, title)
            XCTAssertEqual(control.value as? String, "At least 1")
        }
        let uppercase = app.steppers["generatorUppercaseStepper"]
        let frame = uppercase.frame
        XCTAssertFalse(frame.isEmpty)
        XCTAssertTrue(app.frame.contains(frame))
        for (fraction, before, after) in [
            (0.25, "At least 1", "Off"), (0.75, "Off", "At least 1"),
            (0.75, "At least 1", "At least 2"), (0.25, "At least 2", "At least 1"),
        ] {
            let control = try uppercase.snapshot()
            XCTAssertTrue(control.isEnabled)
            XCTAssertTrue(uppercase.isHittable)
            XCTAssertEqual(control.frame, frame)
            XCTAssertEqual(control.value as? String, before)
            let target = uppercase.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5))
            let point = target.screenPoint
            XCTAssertEqual(point.x, frame.minX + frame.width * fraction, accuracy: 0.5)
            XCTAssertEqual(point.y, frame.midY, accuracy: 0.5)
            target.tap()
            XCTAssertEqual(uppercase.value as? String, after)
        }
        assertPinned(copy: "Copy Password", option: app.steppers.firstMatch)
        app.segmentedControls.buttons["Passphrase"].tap()
        let capitalize = app.switches["Capitalize words"]
        XCTAssertTrue(capitalize.waitForExistence(timeout: 10))
        assertPinned(copy: "Copy Passphrase", option: capitalize)
        recordPhase("pinned complete")
    }

    @MainActor
    private func assertPinned(copy label: String, option: XCUIElement) {
        let output = app.textViews["generatorOutput"]
        let regenerate = app.buttons["Regenerate"]
        let copy = app.buttons[label]
        let outputY = output.frame.minY
        let regenerateY = regenerate.frame.minY
        let copyY = copy.frame.minY
        XCTAssertTrue(option.isHittable)
        option.swipeUp()
        XCTAssertEqual(output.frame.minY, outputY, accuracy: 0.5)
        XCTAssertEqual(regenerate.frame.minY, regenerateY, accuracy: 0.5)
        XCTAssertEqual(copy.frame.minY, copyY, accuracy: 0.5)
        XCTAssertTrue(regenerate.isEnabled)
        XCTAssertTrue(copy.isEnabled)
        XCTAssertTrue(regenerate.isHittable)
        XCTAssertTrue(copy.isHittable)
    }
}
