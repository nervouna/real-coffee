import CryptoKit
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
    private func boundButton(_ query: XCUIElementQuery, timeout: TimeInterval) throws -> XCUIElement {
        let buttons = query.allElementsBoundByAccessibilityElement
        if buttons.isEmpty {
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
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()
        recordPhase(phase, checkpoint: "launched")
        let tab = try boundButton(app.tabBars.buttons.matching(identifier: "Generator"), timeout: 20)
        recordPhase(phase, checkpoint: "tab found")
        tab.tap()
        recordPhase(phase, checkpoint: "tab tapped")
    }

    private struct ReviewEndpoint: Encodable {
        let binding: String
        let length: Int
        let before: [String: [Int]]
        let after: [String: [Int]]
        let stepper: ControlPixels
        let slider: ControlPixels
    }

    private struct ControlPixels: Encodable {
        let width: Int
        let height: Int
        let pixels: Data
        let sample: String

        private static func rgba(_ image: CGImage) -> Data? {
            let stride = image.width * 4
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let color = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil, width: image.width, height: image.height,
                      bitsPerComponent: 8, bytesPerRow: stride, space: color, bitmapInfo: format
                  )
            else { return nil }
            context.setBlendMode(.copy)
            let bounds = CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
            context.draw(image, in: bounds)
            guard let bytes = context.data else { return nil }
            return Data(bytes: bytes, count: stride * image.height)
        }

        @MainActor
        init?(
            _ element: XCUIElement, key: String, rect: [Int], screen: CGImage, application: CGImage,
            binding: String, length: Int
        ) {
            let frame = CGRect(
                x: CGFloat(rect[0]), y: CGFloat(rect[1]),
                width: CGFloat(rect[2] - rect[0]), height: CGFloat(rect[3] - rect[1])
            )
            let interior = frame.insetBy(dx: 3, dy: 3)
            let live = element.frame.applying(CGAffineTransform(scaleX: 3, y: 3)).integral
            guard element.isHittable, live == frame, !interior.isEmpty, let crop = screen.cropping(to: interior),
                  let sample = Self.rgba(crop),
                  let image = application.cropping(to: live),
                  let pixels = Self.rgba(image)
            else { return nil }
            width = image.width
            height = image.height
            self.pixels = pixels
            let coordinates = rect.map { String($0) }.joined(separator: ":")
            let prefix = Data("\(binding):\(length):\(key):\(coordinates):".utf8)
            self.sample = iOSGeneratorStableLayoutTests.digest(prefix + sample)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    private func attachScreenshot(_ name: String, length: Int, layout: PasswordLayout) -> ReviewEndpoint? {
        autoreleasepool {
            let screenshot = XCUIScreen.main.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)

            func report(_ stage: String) {
                XCTContext.runActivity(named: "Generator capture \(length) \(stage)") { _ in }
            }

            guard let binding = ProcessInfo.processInfo.environment["RC_GENERATOR_REVIEW"] else {
                report("inactive")
                return nil
            }
            guard app.launchArguments == ["-rcUITestFixture"], app.state == .runningForeground,
                  layout.label == "Length: \(length)", layout.output.value.count == length,
                  let screen = screenshot.image.cgImage, screen.width == 1206, screen.height == 2622,
                  app.frame == layout.snapshot.frame else {
                report("source")
                return nil
            }
            guard let before = layout.snapshot.reviewGeometry(layout) else {
                report("geometry")
                return nil
            }
            guard let application = app.screenshot().image.cgImage,
                  application.width == screen.width, application.height == screen.height,
                  let stepperRect = before["stepper"], let sliderRect = before["slider"],
                  let stepper = ControlPixels(
                      lengthStepper, key: "stepper", rect: stepperRect, screen: screen, application: application,
                      binding: binding, length: length
                  ),
                  let slider = ControlPixels(
                      lengthSlider, key: "slider", rect: sliderRect, screen: screen, application: application,
                      binding: binding, length: length
                  ) else {
                report("pixels")
                return nil
            }
            guard let snapshot = try? GeneratorSnapshot(app), app.state == .runningForeground,
                  let after = snapshot.reviewGeometry(layout), after == before else {
                report("unstable")
                return nil
            }
            report("captured")
            return ReviewEndpoint(
                binding: binding, length: length, before: before, after: after,
                stepper: stepper, slider: slider
            )
        }
    }

    private func attachReview(_ low: ReviewEndpoint?, _ high: ReviewEndpoint?) throws {
        guard let low, let high else { return }
        let data = try JSONEncoder().encode([low, high])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "review-generator-\(Self.digest(data))"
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
    private func lengthControls() throws -> PasswordLayout {
        let snapshot = try selectPasswordMode()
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
    private struct GeneratorSnapshot {
        let root: any XCUIElementSnapshot
        let frame: CGRect
        var passwordSegments = [any XCUIElementSnapshot]()
        var sliders = [any XCUIElementSnapshot]()
        var steppers = [any XCUIElementSnapshot]()
        var wordSteppers = [any XCUIElementSnapshot]()
        var headers = [any XCUIElementSnapshot]()
        var outputs = [any XCUIElementSnapshot]()
        var buttons = [any XCUIElementSnapshot]()

        private static func matches(_ element: any XCUIElementSnapshot, _ name: String) -> Bool {
            element.identifier == name || element.label == name
        }

        init(_ app: XCUIApplication) throws {
            let root = try app.snapshot()
            self.root = root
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
                case .slider where Self.matches(element, "generatorLengthSlider"):
                    sliders.append(element)
                case .stepper where Self.matches(element, "generatorLengthStepper"):
                    steppers.append(element)
                case .stepper where Self.matches(element, "generatorWordsStepper"):
                    wordSteppers.append(element)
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

        func reviewGeometry(_ layout: PasswordLayout) -> [String: [Int]]? {
            guard frame == CGRect(x: 0, y: 0, width: 402, height: 874),
                  outputs.count == 1, let output = outputs.first,
                  output.value as? String == layout.output.value,
                  buttons.count == 1, let button = buttons.first,
                  sliders.count == 1, let slider = sliders.first,
                  steppers.count == 1, let stepper = steppers.first,
                  slider.identifier == "generatorLengthSlider", slider.frame == layout.slider,
                  stepper.identifier == "generatorLengthStepper", stepper.frame == layout.stepper,
                  stepper.label == layout.label, slider.frame.intersection(stepper.frame).isEmpty
            else { return nil }

            let windows = root.children.filter { $0.elementType == .window }
            guard windows.count == 1, windows.first?.frame == frame else { return nil }
            var pending = root.children.map { ($0, frame, false) }
            while let (element, container, listChild) = pending.popLast() {
                if element.elementType == .slider && element.identifier == "generatorLengthSlider" { continue }
                if element.elementType == .stepper && element.identifier == "generatorLengthStepper" { continue }
                if [.alert, .sheet, .keyboard, .popover].contains(element.elementType) { return nil }
                let children = element.children
                if !children.isEmpty {
                    let list = element.elementType == .collectionView || element.elementType == .table
                    let bounds = list || element.elementType == .cell ? element.frame : container
                    pending.append(contentsOf: children.map { ($0, bounds, list) })
                    continue
                }
                guard !element.frame.isEmpty else { continue }
                guard element.frame.intersects(slider.frame) || element.frame.intersects(stepper.frame) else { continue }
                let blank = element.identifier.isEmpty && element.label.isEmpty && element.title.isEmpty
                    && element.value == nil && element.placeholderValue == nil && !element.isSelected
                guard isGeneratorBackground(
                    type: element.elementType, blank: blank, frame: element.frame, container: container, listChild: listChild
                ) else { return nil }
            }

            var regions = [String: [Int]]()
            let frames = [
                "screen": frame, "output": output.frame, "regenerate": button.frame,
                "slider": slider.frame, "stepper": stepper.frame
            ]
            for (name, rect) in frames {
                guard !rect.isEmpty, frame.contains(rect) else { return nil }
                let pixels = rect.applying(CGAffineTransform(scaleX: 3, y: 3)).integral
                regions[name] = [Int(pixels.minX), Int(pixels.minY), Int(pixels.maxX), Int(pixels.maxY)]
            }
            return regions
        }

        func single(_ matches: [any XCUIElementSnapshot], _ name: String) throws -> any XCUIElementSnapshot {
            XCTAssertEqual(matches.count, 1, name)
            return try XCTUnwrap(matches.first)
        }

        func wordsY() throws -> CGFloat {
            try single(wordSteppers, "generatorWordsStepper").frame.minY
        }
    }

    @MainActor
    private struct GeneratedOutput {
        let appFrame: CGRect
        let header: CGFloat
        let value: String
        let regenerate: CGRect
        let canRegenerate: Bool

        init(_ snapshot: GeneratorSnapshot) throws {
            appFrame = snapshot.frame
            header = try snapshot.single(snapshot.headers, "Generated Output").frame.minY
            let output = try snapshot.single(snapshot.outputs, "generatorOutput")
            value = try XCTUnwrap(output.value as? String)
            let button = try snapshot.single(snapshot.buttons, "Regenerate")
            regenerate = button.frame
            canRegenerate = button.isEnabled
        }

        func coordinateOffset(x: CGFloat, y: CGFloat) -> CGVector {
            CGVector(
                dx: (x - appFrame.minX) / appFrame.width,
                dy: (y - appFrame.minY) / appFrame.height
            )
        }
    }

    @MainActor
    private func regenerate(_ output: GeneratedOutput) throws -> GeneratorSnapshot {
        XCTAssertTrue(output.canRegenerate)
        XCTAssertFalse(output.regenerate.isEmpty)
        XCTAssertTrue(output.appFrame.contains(output.regenerate))
        return try autoreleasepool {
            let center = output.coordinateOffset(x: output.regenerate.midX, y: output.regenerate.midY)
            let start = ProcessInfo.processInfo.systemUptime
            app.coordinate(withNormalizedOffset: center).tap()
            let tapped = ProcessInfo.processInfo.systemUptime
            tapSeconds += tapped - start
            let snapshot = try GeneratorSnapshot(app)
            snapshotSeconds += ProcessInfo.processInfo.systemUptime - tapped
            return snapshot
        }
    }

    @MainActor
    private struct PasswordLayout {
        let snapshot: GeneratorSnapshot
        let slider: CGRect
        let stepper: CGRect
        let label: String
        let output: GeneratedOutput

        init(_ app: XCUIApplication) throws {
            try self.init(GeneratorSnapshot(app))
        }

        init(_ snapshot: GeneratorSnapshot) throws {
            self.snapshot = snapshot
            slider = try snapshot.single(snapshot.sliders, "generatorLengthSlider").frame
            let control = try snapshot.single(snapshot.steppers, "generatorLengthStepper")
            stepper = control.frame
            label = control.label
            output = try GeneratedOutput(snapshot)
        }

        var offsets: (slider: CGFloat, stepper: CGFloat, height: CGFloat) {
            (slider.minY - output.header, stepper.minY - output.header, slider.height)
        }

        func assertSingleOutput(length: Int) {
            XCTAssertEqual(output.value.count, length)
        }

        func measuredLength() throws -> Int {
            let length = try XCTUnwrap(Int(label.filter(\.isNumber)))
            let validLength = (8...128).contains(length) ? length : nil
            return try XCTUnwrap(validLength, "Unexpected generator length: \(length)")
        }

        func dragSlider(in app: XCUIApplication, increasing: Bool) throws {
            let range = 8...64
            let value = min(try measuredLength(), range.upperBound)
            let fraction = CGFloat(value - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
            let track = slider.insetBy(dx: slider.height / 2, dy: 0)
            XCTAssertFalse(track.isEmpty)
            XCTAssertTrue(output.appFrame.contains(slider))
            let thumbX = track.minX + fraction * track.width
            let edgeX = increasing ? slider.maxX : slider.minX
            let thumb = app.coordinate(withNormalizedOffset: output.coordinateOffset(x: thumbX, y: slider.midY))
            let edge = thumb.withOffset(CGVector(dx: edgeX - thumbX, dy: 0))
            thumb.press(forDuration: 0.1, thenDragTo: edge, withVelocity: .fast, thenHoldForDuration: 0.1)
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
    private func boundDecrementButton() throws -> XCUIElement {
        let stepper = app.steppers.matching(identifier: "generatorLengthStepper").element
        let buttons = stepper.buttons.allElementsBoundByAccessibilityElement
        XCTAssertEqual(buttons.count, 2)
        let decrement = try XCTUnwrap(buttons.first)
        let increment = try XCTUnwrap(buttons.last)
        XCTAssertLessThan(decrement.frame.midX, increment.frame.midX)
        return decrement
    }

    @MainActor
    private func setLength(_ target: Int, from initial: PasswordLayout, traceSlider: Bool = false) throws -> PasswordLayout {
        let increasing = target == 128
        try initial.dragSlider(in: app, increasing: increasing)
        var button = lengthStepper.buttons.element(boundBy: increasing ? 1 : 0)
        if increasing {
            recordPhase("length press")
            button.press(forDuration: 8)
            recordPhase("length measure")
        } else if traceSlider {
            recordPhase("slider measure")
        }
        var layout = try PasswordLayout(app)
        let measured = try layout.measuredLength()
        let taps = abs(target - measured)
        if taps > 0 {
            if increasing {
                recordPhase("length correct")
            } else if traceSlider {
                recordPhase("slider correct")
            }
            if !increasing && taps > 1 {
                button = try boundDecrementButton()
            }
            if traceSlider { recordPhase("slider taps") }
            for _ in 0..<taps {
                button.tap()
            }
            if traceSlider { recordPhase("slider remeasure") }
            layout = try PasswordLayout(app)
        } else if traceSlider {
            recordPhase("slider no-correction")
        }
        XCTAssertEqual(layout.label, "Length: \(target)")
        layout.assertSingleOutput(length: target)
        return layout
    }

    @MainActor
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() throws {
        try launchGenerator("length controls")
        let controls = try lengthControls()
        recordPhase("length minimum")
        let minimum = try setLength(8, from: controls)
        let short = minimum.offsets
        recordPhase("length capture-8")
        let low = attachScreenshot("generator-length-8", length: 8, layout: minimum)

        recordPhase("length maximum")
        var layout = try setLength(128, from: minimum)
        let long = layout.offsets
        recordPhase("length capture-128")
        let high = attachScreenshot("generator-length-max", length: 128, layout: layout)
        XCTAssertEqual(long.slider, short.slider, accuracy: 0.5)
        XCTAssertEqual(long.stepper, short.stepper, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5)

        XCTAssertEqual(app.buttons.matching(identifier: "Regenerate").count, 1)
        for attempt in 1...20 {
            recordPhase("length regenerate-\(attempt)")
            let previous = layout.output.value
            let snapshot = try regenerate(layout.output)
            layout = try PasswordLayout(snapshot)
            layout.assertSingleOutput(length: 128)
            let changed = layout.output.value != previous
            XCTAssertTrue(changed, "regeneration \(attempt)")
            let after = layout.offsets
            XCTAssertEqual(after.slider, short.slider, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.stepper, short.stepper, accuracy: 0.5, "regeneration \(attempt)")
            XCTAssertEqual(after.height, short.height, accuracy: 0.5, "regeneration \(attempt)")
        }
        recordPhase("length complete")
        try attachReview(low, high)
    }

    @MainActor
    func testPassphraseControlsStayPutAcrossRegenerations() throws {
        try launchGenerator("passphrase controls")
        _ = try selectPasswordMode()
        app.segmentedControls.buttons["Passphrase"].tap()
        var snapshot = try GeneratorSnapshot(app)
        if snapshot.wordSteppers.isEmpty {
            let words = app.steppers["generatorWordsStepper"]
            XCTAssertTrue(words.exists || words.waitForExistence(timeout: 10))
            snapshot = try GeneratorSnapshot(app)
        }
        var output = try GeneratedOutput(snapshot)
        let header = output.header
        let rest = try snapshot.wordsY() - header
        XCTAssertEqual(app.buttons.matching(identifier: "Regenerate").count, 1)
        for attempt in 1...20 {
            recordPhase("passphrase regenerate-\(attempt)")
            let previous = output.value
            snapshot = try regenerate(output)
            output = try GeneratedOutput(snapshot)
            let changed = output.value != previous
            XCTAssertTrue(changed, "regeneration \(attempt)")
            let after = try snapshot.wordsY() - header
            XCTAssertEqual(after, rest, accuracy: 0.5, "regeneration \(attempt)")
        }
        recordPhase("passphrase complete")
    }

    @MainActor
    func testSliderPositionHoldsWhileTheSliderIsDragged() throws {
        try launchGenerator("slider controls")
        recordPhase("slider discover")
        let controls = try lengthControls()
        recordPhase("slider initial-drag")
        let restY = try setLength(8, from: controls, traceSlider: true).slider.minY
        recordPhase("slider minimum-ready")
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

private func isGeneratorBackground(
    type: XCUIElement.ElementType, blank: Bool, frame: CGRect, container: CGRect, listChild: Bool
) -> Bool {
    guard type == .other, blank, !container.isEmpty else { return false }
    if frame == container { return true }
    return listChild && frame.contains(container) && frame.midX == container.midX
}

final class iOSGeneratorCaptureTests: XCTestCase {
    func testOnlyAnonymousContainerBackgroundsCanIntersectControls() {
        let cell = CGRect(x: 20, y: 391, width: 400, height: 61)
        let list = CGRect(x: 0, y: 391, width: 440, height: 565)
        let backdrop = CGRect(x: -20, y: -714, width: 480, height: 2498)
        XCTAssertTrue(isGeneratorBackground(type: .other, blank: true, frame: cell, container: cell, listChild: false))
        XCTAssertTrue(isGeneratorBackground(type: .other, blank: true, frame: backdrop, container: list, listChild: true))
        XCTAssertFalse(isGeneratorBackground(type: .other, blank: false, frame: cell, container: cell, listChild: false))
        XCTAssertFalse(isGeneratorBackground(type: .other, blank: true, frame: backdrop, container: list, listChild: false))
        XCTAssertFalse(isGeneratorBackground(type: .other, blank: true, frame: cell, container: list, listChild: true))
        for type in [XCUIElement.ElementType.staticText, .textView, .button, .image, .window] {
            XCTAssertFalse(isGeneratorBackground(type: type, blank: true, frame: cell, container: cell, listChild: false))
        }
    }
}
