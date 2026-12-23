import CryptoKit
import UIKit
import XCTest
import notify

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
    private func launchGenerator(_ phase: String, reviewBinding: String? = nil) throws {
        startedAt = ProcessInfo.processInfo.systemUptime
        continueAfterFailure = false
        XCTAssertTrue(Self.sessionPrepared, "Generator fixture preparation failed")
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launchEnvironment["RC_GENERATOR_REVIEW"] = reviewBinding
        app.launch()
        recordPhase(phase, checkpoint: "launched")
        let tab = try boundButton(app.tabBars.buttons.matching(identifier: "Generator"), timeout: 20)
        recordPhase(phase, checkpoint: "tab found")
        tab.tap()
        recordPhase(phase, checkpoint: "tab tapped")
    }

    private enum CaptureFailure: String, Error, Hashable {
        case inactive
        case source
        case appVisibility = "app-visibility"
        case foreignWindow = "foreign-window"
        case surfaceBounds = "surface-bounds"
        case surfaceVisibility = "surface-visibility"
        case surfaceObstruction = "surface-obstruction"
        case raster
        case channel = "capture-channel"
        case snapshot = "ax-snapshot"
        case liveSliderIdentity = "live-slider-identity"
        case liveSliderFrame = "live-slider-frame"
        case liveSliderHit = "live-slider-hit"
        case liveStepperIdentity = "live-stepper-identity"
        case liveStepperFrame = "live-stepper-frame"
        case liveStepperLabel = "live-stepper-label"
        case liveStepperActions = "live-stepper-actions"
        case liveStepperActionFrame = "live-stepper-action-frame"
        case liveStepperActionState = "live-stepper-action-state"
        case liveStepperActionHit = "live-stepper-action-hit"
        case liveStepperActionUnstable = "live-stepper-action-unstable"
        case outputIdentity = "ax-output-identity"
        case outputValue = "ax-output-value"
        case regenerateIdentity = "ax-regenerate-identity"
        case regenerateFrame = "ax-regenerate-frame"
        case sliderIdentity = "ax-slider-identity"
        case sliderFrame = "ax-slider-frame"
        case stepperIdentity = "ax-stepper-identity"
        case stepperFrame = "ax-stepper-frame"
        case stepperLabel = "ax-stepper-label"
        case markers = "ax-markers"
        case markerFrame = "ax-marker-frame"
        case bounds = "ax-bounds"
        case hostFrame = "ax-host-frame"
        case containment = "ax-control-containment"
        case outputSeparation = "ax-output-separation"
        case hostOverlap = "ax-host-overlap"
        case obstruction = "ax-obstruction"
        case response = "proof-response"
        case request = "proof-request"
        case binding = "proof-binding"
        case proofBounds = "proof-bounds"
        case payload = "proof-payload"
        case unstable

        init?(surfaceStage: Substring) {
            switch surfaceStage {
            case "app-visibility": self = .appVisibility
            case "foreign-window": self = .foreignWindow
            case "surface-bounds": self = .surfaceBounds
            case "surface-visibility": self = .surfaceVisibility
            case "surface-obstruction": self = .surfaceObstruction
            case "raster": self = .raster
            default: return nil
            }
        }
    }

    private struct CaptureFailures: Error {
        let codes: [CaptureFailure]
    }

    private enum ProofResponse: Equatable {
        case proof(String)
        case failure(CaptureFailure)

        init(value: Any?, request: UInt64) {
            guard let value = value as? String else {
                self = .failure(.response)
                return
            }
            if value == "capture-channel" {
                self = .failure(.channel)
                return
            }
            let prefix = "\(request):"
            guard value.hasPrefix(prefix) else {
                self = .failure(.request)
                return
            }
            let response = value.dropFirst(prefix.count)
            if let failure = CaptureFailure(surfaceStage: response) {
                self = .failure(failure)
            } else {
                self = .proof(String(response))
            }
        }

        func verifiedValue() throws -> String {
            switch self {
            case let .proof(value): return value
            case let .failure(code): throw code
            }
        }
    }

    private struct ReviewGeometry: Equatable {
        let frames: [String: CGRect]
        let proofs: [String: ProofResponse]
        let unobstructed: Bool

        var pixelFrames: [String: [Int]] {
            frames.mapValues { frame in
                let pixels = frame.applying(CGAffineTransform(scaleX: 3, y: 3)).integral
                return [Int(pixels.minX), Int(pixels.minY), Int(pixels.maxX), Int(pixels.maxY)]
            }
        }
    }

    private struct ReviewEndpoint: Encodable {
        let binding: String
        let length: Int
        let before: [String: [Int]]
        let after: [String: [Int]]
        let stepper: ControlPixels
        let slider: ControlPixels
    }

    private struct ReviewFailure: Encodable {
        let binding: String
        let failures: [String: [String]]
    }

    private struct ControlPixels: Encodable {
        let raster: Data
        let proof: String
        let axProof: String

        init(key: String, geometry: ReviewGeometry, binding: String, length: Int) throws {
            let frames = geometry.pixelFrames
            guard let host = frames["\(key)-host"], let control = frames[key] else { throw CaptureFailure.bounds }
            guard let response = geometry.proofs[key] else { throw CaptureFailure.response }
            let value = try response.verifiedValue()
            guard value.utf8.count <= 60_256 else { throw CaptureFailure.payload }
            let identity = "isolated-v2:\(binding):\(length):\(key):"
            guard value.hasPrefix(identity) else { throw CaptureFailure.binding }
            let hostCoordinates = host.map { String($0) }.joined(separator: ":")
            let prefix = "\(identity)\(hostCoordinates):"
            guard value.hasPrefix(prefix) else { throw CaptureFailure.proofBounds }
            let fields = value.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[0].utf8.count == 64, fields[1].utf8.count <= 60_000,
                  let raster = Data(base64Encoded: String(fields[1])), (1...45_000).contains(raster.count),
                  fields[0] == iOSGeneratorStableLayoutTests.digest(Data(prefix.utf8) + raster)
            else { throw CaptureFailure.payload }
            let proof = prefix + String(fields[0])
            let axCoordinates = control.map { String($0) }.joined(separator: ":")
            let envelope = "ui-ax-v1:\(axCoordinates):\(hostCoordinates):\(proof):"
            self.raster = raster
            self.proof = proof
            axProof = iOSGeneratorStableLayoutTests.digest(Data(envelope.utf8) + raster)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    private func attachLocalScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func isolatedReview(length: Int, layout: PasswordLayout) -> Result<ReviewEndpoint, CaptureFailures> {
        autoreleasepool {
            var failures = Set<CaptureFailure>()

            func report(_ stage: String) {
                XCTContext.runActivity(named: "Generator capture \(length) \(stage)") { _ in }
            }

            func rejected() -> Result<ReviewEndpoint, CaptureFailures> {
                let codes = failures.sorted { $0.rawValue < $1.rawValue }
                for code in codes { report(code.rawValue) }
                return .failure(CaptureFailures(codes: codes))
            }

            @discardableResult
            func inspect<T>(_ check: () throws -> T) -> T? {
                do {
                    return try check()
                } catch let failure as CaptureFailure {
                    failures.insert(failure)
                } catch {
                    failures.insert(.snapshot)
                }
                return nil
            }

            guard let binding = ProcessInfo.processInfo.environment["RC_GENERATOR_REVIEW"] else {
                failures.insert(.inactive)
                return rejected()
            }
            guard app.launchArguments == ["-rcUITestFixture"], app.launchEnvironment["RC_GENERATOR_REVIEW"] == binding,
                  binding.utf8.count == 64, binding.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  layout.label == "Length: \(length)", layout.output.value.count == length,
                  length == 8 || length == 128 else {
                failures.insert(.source)
                return rejected()
            }
            guard app.state == .runningForeground else {
                failures.insert(.appVisibility)
                return rejected()
            }
            guard app.frame == layout.output.appFrame else {
                failures.insert(.bounds)
                return rejected()
            }

            inspect { try verifyLiveSlider(layout) }
            let actionsBefore = inspect { try liveStepperActions(layout, length: length) }
            let first: UInt64 = length == 8 ? 1 : 3
            let before = inspect { try reviewGeometry(layout, binding: binding, request: first) }
            let after = inspect { try reviewGeometry(layout, binding: binding, request: first + 1) }
            if app.state == .runningForeground {
                inspect { try verifyLiveSlider(layout) }
                let actionsAfter = inspect { try liveStepperActions(layout, length: length) }
                if let actionsBefore, let actionsAfter, actionsBefore != actionsAfter {
                    failures.insert(.liveStepperActionUnstable)
                }
            } else {
                failures.insert(.appVisibility)
            }
            if let before, let after, before != after { failures.insert(.unstable) }

            func inspectSnapshot(_ geometry: ReviewGeometry) -> (stepper: ControlPixels?, slider: ControlPixels?) {
                if !geometry.unobstructed { failures.insert(.obstruction) }
                let stepper = inspect { try ControlPixels(key: "stepper", geometry: geometry, binding: binding, length: length) }
                let slider = inspect { try ControlPixels(key: "slider", geometry: geometry, binding: binding, length: length) }
                return (stepper, slider)
            }

            let pixels = before.map(inspectSnapshot)
            if let after, after != before { _ = inspectSnapshot(after) }
            guard failures.isEmpty, let before, let after, let stepper = pixels?.stepper, let slider = pixels?.slider
            else { return rejected() }
            report("captured")
            return .success(ReviewEndpoint(
                binding: binding, length: length, before: before.pixelFrames, after: after.pixelFrames,
                stepper: stepper, slider: slider
            ))
        }
    }

    @MainActor
    private func reviewGeometry(_ layout: PasswordLayout, binding: String, request: UInt64) throws -> ReviewGeometry {
        let name = "io.damao.realcoffee.generator-review.\(binding)"
        var token: Int32 = 0
        guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else { throw CaptureFailure.channel }
        defer { _ = notify_cancel(token) }
        guard notify_set_state(token, request) == NOTIFY_STATUS_OK else { throw CaptureFailure.channel }
        let snapshot = try? GeneratorSnapshot(app)
        guard notify_set_state(token, 0) == NOTIFY_STATUS_OK else { throw CaptureFailure.channel }
        guard let snapshot else { throw CaptureFailure.snapshot }
        return try snapshot.reviewGeometry(layout, request: request)
    }

    @MainActor
    private func verifyLiveSlider(_ layout: PasswordLayout) throws {
        let sliders = app.sliders.matching(identifier: "generatorLengthSlider").allElementsBoundByAccessibilityElement
        guard sliders.count == 1, let slider = sliders.first, slider.identifier == "generatorLengthSlider"
        else { throw CaptureFailure.liveSliderIdentity }
        let frame = slider.frame
        guard frame == layout.slider, !frame.isEmpty, layout.output.appFrame.contains(frame)
        else { throw CaptureFailure.liveSliderFrame }
        guard slider.isHittable else { throw CaptureFailure.liveSliderHit }
    }

    @MainActor
    private func liveStepperActions(_ layout: PasswordLayout, length: Int) throws -> [CGRect] {
        let steppers = app.steppers.matching(identifier: "generatorLengthStepper").allElementsBoundByAccessibilityElement
        guard steppers.count == 1, let stepper = steppers.first, stepper.identifier == "generatorLengthStepper"
        else { throw CaptureFailure.liveStepperIdentity }
        let frame = stepper.frame
        guard frame == layout.stepper, !frame.isEmpty, layout.output.appFrame.contains(frame)
        else { throw CaptureFailure.liveStepperFrame }
        guard stepper.label == layout.label else { throw CaptureFailure.liveStepperLabel }
        let buttons = stepper.buttons.allElementsBoundByAccessibilityElement
        guard buttons.count == 2, let decrement = buttons.first, let increment = buttons.last
        else { throw CaptureFailure.liveStepperActions }
        let decrementFrame = decrement.frame
        let incrementFrame = increment.frame
        guard !decrementFrame.isEmpty, !incrementFrame.isEmpty, frame.contains(decrementFrame),
              frame.contains(incrementFrame), decrementFrame.maxX <= incrementFrame.minX
        else { throw CaptureFailure.liveStepperActionFrame }
        guard decrement.isEnabled == (length == 128), increment.isEnabled == (length == 8)
        else { throw CaptureFailure.liveStepperActionState }
        let availableAction = length == 8 ? increment : decrement
        guard availableAction.isHittable else { throw CaptureFailure.liveStepperActionHit }
        return [decrementFrame, incrementFrame]
    }

    private func attachReview(
        _ low: Result<ReviewEndpoint, CaptureFailures>, _ high: Result<ReviewEndpoint, CaptureFailures>, binding: String?
    ) throws {
        let encoder = JSONEncoder()
        let data: Data
        if case let .success(lowEndpoint) = low, case let .success(highEndpoint) = high {
            data = try encoder.encode([lowEndpoint, highEndpoint])
        } else {
            guard let binding else { return }
            var failures = [String: [String]]()
            if case let .failure(result) = low { failures["8"] = result.codes.map(\.rawValue) }
            if case let .failure(result) = high { failures["128"] = result.codes.map(\.rawValue) }
            data = try encoder.encode(ReviewFailure(binding: binding, failures: failures))
        }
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
        let frame: CGRect
        private static let markerIDs: Set<String> = [
            "generatorReviewProof-slider", "generatorReviewCorner-slider",
            "generatorReviewProof-stepper", "generatorReviewCorner-stepper",
        ]
        var reviewMarkers = [String: [any XCUIElementSnapshot]]()
        let reviewRoot: any XCUIElementSnapshot
        var blocksReview = false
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
            reviewRoot = root
            frame = root.frame
            var pending = root.children
            while let element = pending.popLast() {
                let children = element.children
                pending.append(contentsOf: children)
                if element.identifier.hasPrefix("generatorReviewProof-") || element.identifier.hasPrefix("generatorReviewCorner-") {
                    reviewMarkers[element.identifier, default: []].append(element)
                }
                switch element.elementType {
                case .alert, .sheet, .keyboard, .popover:
                    blocksReview = true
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

        private func marker(_ id: String) throws -> any XCUIElementSnapshot {
            guard let matches = reviewMarkers[id], matches.count == 1, let marker = matches.first, marker.children.isEmpty
            else { throw CaptureFailure.markers }
            guard marker.frame.size == CGSize(width: 1, height: 1), frame.contains(marker.frame)
            else { throw CaptureFailure.markerFrame }
            return marker
        }

        private func reviewHost(_ key: String, request: UInt64) throws -> (CGRect, ProofResponse) {
            let anchor = try marker("generatorReviewProof-\(key)")
            let corner = try marker("generatorReviewCorner-\(key)")
            guard anchor.frame.maxX <= corner.frame.minX, anchor.frame.maxY <= corner.frame.minY
            else { throw CaptureFailure.markerFrame }
            return (anchor.frame.union(corner.frame), ProofResponse(value: anchor.value, request: request))
        }

        func reviewGeometry(_ layout: PasswordLayout, request: UInt64) throws -> ReviewGeometry {
            guard frame == CGRect(x: 0, y: 0, width: 402, height: 874) else { throw CaptureFailure.bounds }
            let windows = reviewRoot.children.filter { $0.elementType == .window }
            guard windows.count == 1, windows.first?.frame == frame else { throw CaptureFailure.foreignWindow }
            guard !blocksReview else { throw CaptureFailure.obstruction }
            guard Set(reviewMarkers.keys) == Self.markerIDs else { throw CaptureFailure.markers }
            guard outputs.count == 1, let output = outputs.first else { throw CaptureFailure.outputIdentity }
            guard output.value as? String == layout.output.value else { throw CaptureFailure.outputValue }
            guard buttons.count == 1, let button = buttons.first else { throw CaptureFailure.regenerateIdentity }
            guard !button.frame.isEmpty, frame.contains(button.frame) else { throw CaptureFailure.regenerateFrame }
            guard sliders.count == 1, let slider = sliders.first, slider.identifier == "generatorLengthSlider"
            else { throw CaptureFailure.sliderIdentity }
            guard slider.frame == layout.slider, !slider.frame.isEmpty, frame.contains(slider.frame)
            else { throw CaptureFailure.sliderFrame }
            guard steppers.count == 1, let stepper = steppers.first, stepper.identifier == "generatorLengthStepper"
            else { throw CaptureFailure.stepperIdentity }
            guard stepper.frame == layout.stepper, !stepper.frame.isEmpty, frame.contains(stepper.frame)
            else { throw CaptureFailure.stepperFrame }
            guard stepper.label == layout.label else { throw CaptureFailure.stepperLabel }

            let (sliderHost, sliderProof) = try reviewHost("slider", request: request)
            let (stepperHost, stepperProof) = try reviewHost("stepper", request: request)
            guard !sliderHost.isEmpty, !stepperHost.isEmpty, frame.contains(sliderHost), frame.contains(stepperHost)
            else { throw CaptureFailure.hostFrame }
            guard sliderHost.contains(slider.frame), stepperHost.contains(stepper.frame)
            else { throw CaptureFailure.containment }
            guard !output.frame.isEmpty, frame.contains(output.frame),
                  max(output.frame.maxY, button.frame.maxY) + 36 <= stepperHost.minY
            else { throw CaptureFailure.outputSeparation }
            guard stepperHost.maxY <= sliderHost.minY else { throw CaptureFailure.hostOverlap }
            let unobstructed = reviewUnobstructed(sliderHost: sliderHost, stepperHost: stepperHost, stepperLabel: layout.label)
            let frames = [
                "screen": frame, "output": output.frame, "regenerate": button.frame,
                "slider": slider.frame, "stepper": stepper.frame, "slider-host": sliderHost, "stepper-host": stepperHost
            ]
            return ReviewGeometry(
                frames: frames, proofs: ["slider": sliderProof, "stepper": stepperProof], unobstructed: unobstructed
            )
        }

        private func reviewUnobstructed(sliderHost: CGRect, stepperHost: CGRect, stepperLabel: String) -> Bool {
            var allowedLabels = 1
            var pending = reviewRoot.children.map { ($0, frame, false) }
            while let (element, container, listChild) = pending.popLast() {
                switch (element.elementType, element.identifier) {
                case (.slider, "generatorLengthSlider"), (.stepper, "generatorLengthStepper"):
                    continue
                default:
                    break
                }
                let children = element.children
                if !children.isEmpty {
                    let isControl = [.button, .slider, .stepper, .staticText, .textView, .image].contains(element.elementType)
                    if isControl && (element.frame.intersects(sliderHost) || element.frame.intersects(stepperHost)) {
                        return false
                    }
                    let list = element.elementType == .collectionView || element.elementType == .table
                    let bounds = list || element.elementType == .cell ? element.frame : container
                    pending.append(contentsOf: children.map { ($0, bounds, list) })
                    continue
                }
                guard !element.frame.isEmpty, element.frame.intersects(sliderHost) || element.frame.intersects(stepperHost)
                else { continue }
                if Self.markerIDs.contains(element.identifier) {
                    continue
                }
                if element.elementType == .staticText, element.label == stepperLabel, stepperHost.contains(element.frame) {
                    allowedLabels -= 1
                    if allowedLabels < 0 { return false }
                    continue
                }
                guard element.elementType == .other, element.identifier.isEmpty, element.label.isEmpty,
                      element.title.isEmpty, element.value == nil, element.placeholderValue == nil, !element.isSelected,
                      !container.isEmpty else { return false }
                let listBackdrop = listChild && element.frame.contains(container) && element.frame.midX == container.midX
                guard element.frame == container || listBackdrop else { return false }
            }
            return true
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
        let slider: CGRect
        let stepper: CGRect
        let label: String
        let output: GeneratedOutput

        init(_ app: XCUIApplication) throws {
            try self.init(GeneratorSnapshot(app))
        }

        init(_ snapshot: GeneratorSnapshot) throws {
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
        let reviewBinding = ProcessInfo.processInfo.environment["RC_GENERATOR_REVIEW"]
        try launchGenerator("length controls", reviewBinding: reviewBinding)
        let controls = try lengthControls()
        recordPhase("length minimum")
        let minimum = try setLength(8, from: controls)
        let short = minimum.offsets
        recordPhase("length capture-8")
        attachLocalScreenshot("generator-length-8")
        let low = isolatedReview(length: 8, layout: minimum)

        recordPhase("length maximum")
        var layout = try setLength(128, from: minimum)
        let long = layout.offsets
        recordPhase("length capture-128")
        attachLocalScreenshot("generator-length-max")
        let high = isolatedReview(length: 128, layout: layout)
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
        try attachReview(low, high, binding: reviewBinding)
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
