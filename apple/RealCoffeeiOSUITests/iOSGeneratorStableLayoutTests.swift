import CryptoKit
import Darwin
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
    private func boundButton(_ query: XCUIElementQuery, timeout: TimeInterval) async throws -> XCUIElement {
        let clock = ProcessInfo.processInfo
        let deadline = clock.systemUptime + timeout
        var buttons: [XCUIElement] = []
        let predicate = NSPredicate { _, _ in
            MainActor.assumeIsolated {
                guard clock.systemUptime < deadline else { return false }
                buttons = query.allElementsBoundByAccessibilityElement
                guard buttons.count == 1, let button = buttons.first else { return false }
                return button.isEnabled && button.isHittable && clock.systemUptime <= deadline
            }
        }
        let ready = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        let outcome = await XCTWaiter().fulfillment(of: [ready], timeout: max(0, deadline - clock.systemUptime))
        XCTAssertEqual(buttons.count, 1)
        XCTAssertEqual(outcome, .completed)
        let button = outcome == .completed && buttons.count == 1 ? buttons.first : nil
        return try XCTUnwrap(button)
    }

    @MainActor
    private func launchGenerator(_ phase: String, reviewBinding: String? = nil) async throws {
        startedAt = ProcessInfo.processInfo.systemUptime
        continueAfterFailure = false
        XCTAssertTrue(Self.sessionPrepared, "Generator fixture preparation failed")
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launchEnvironment["RC_GENERATOR_REVIEW"] = reviewBinding
        app.launch()
        recordPhase(phase, checkpoint: "launched")
        let tab = try await boundButton(app.tabBars.buttons.matching(identifier: "Generator"), timeout: 20)
        recordPhase(phase, checkpoint: "tab found")
        tab.tap()
        recordPhase(phase, checkpoint: "tab tapped")
    }

    private enum CaptureFailure: String, Error {
        case axMarkers = "ax-markers"
        case axGeometry = "ax-geometry"
        case axBinding = "ax-binding"
        case axRestored = "ax-restored"
        case axObstructions = "ax-obstructions"
        case preflight, hit, synthetic, isolate, traits, encode
        case transport, original, restored, empty, overflow, ink, omission, blanks
        case liveMark = "live-mark"
        case liveGap = "live-gap"
    }

    private enum GapLocation: String, Error, CaseIterable {
        case rowTop = "live-gap-row-top"
        case rowBottom = "live-gap-row-bottom"
        case hostInterior = "live-gap-host-interior"
        case hostEdge = "live-gap-host-edge"
        case outsideHost = "live-gap-outside-host"
        case mixed = "live-gap-mixed"
    }

    private enum ReviewControl: String {
        case stepper, slider
    }

    private struct ReviewGeometry: Equatable {
        let frames: [String: [Int]]
        let actions: [CGRect]
        let actionIDs: [[String]]
    }

    private struct ReviewEndpoint: Encodable {
        let binding: String
        let length: Int
        let before: [String: [Int]]
        let after: [String: [Int]]
        let stepper: ControlPixels
        let slider: ControlPixels
    }

    private struct PlaneRecord: Codable {
        let raster: Data
        let proof: String
        let frame: [Int]
        let ink: [Int]
        let list: [Int]
        let witness: String
    }

    private struct ControlPixels: Encodable {
        let raster: Data
        let proof: String
        let axProof: String
        let ink: CGRect
        let nativeList: CGRect
        let host: CGRect
        let inkEdges: [Int]

        private enum CodingKeys: String, CodingKey {
            case raster, proof, axProof
        }

        init(
            _ record: PlaneRecord, key: String, binding: String, request: UInt64, length: Int, geometry: ReviewGeometry
        ) throws {
            guard request > 255, Int(request & 255) == length, length == 8 || length == 128,
                  let control = geometry.frames[key], let host = geometry.frames["\(key)-host"],
                  host == record.frame, let controlRect = Self.rect(control), let hostRect = Self.rect(host),
                  let ink = Self.rect(record.ink), let nativeList = Self.rect(record.list),
                  hostRect.contains(ink), nativeList.contains(hostRect),
                  ink.contains(CGPoint(x: controlRect.midX, y: controlRect.midY)),
                  (1...45_000).contains(record.raster.count) else { throw CaptureFailure.axBinding }
            if key == "stepper" {
                guard hostRect.contains(controlRect),
                      geometry.actions.allSatisfy({ ink.contains(CGPoint(x: $0.midX, y: $0.midY)) })
                else { throw CaptureFailure.axBinding }
            }
            let hostCoordinates = host.map(String.init).joined(separator: ":")
            let prefix = "isolated-plane-v1:\(binding):\(length):\(key):\(hostCoordinates):"
            let coordinates = record.ink.map(String.init).joined(separator: ":")
            let list = record.list.map(String.init).joined(separator: ":")
            guard record.proof == prefix + iOSGeneratorStableLayoutTests.digest(Data(prefix.utf8) + record.raster),
                  record.witness == iOSGeneratorStableLayoutTests.digest(Data("\(request):\(record.proof):\(coordinates):\(list)".utf8))
            else { throw CaptureFailure.transport }
            let envelope = "ui-ax-v1:\(coordinates):\(hostCoordinates):\(record.proof):"
            raster = record.raster
            proof = record.proof
            axProof = iOSGeneratorStableLayoutTests.digest(Data(envelope.utf8) + raster)
            self.ink = ink
            self.nativeList = nativeList
            self.host = hostRect
            inkEdges = record.ink
        }

        private static func rect(_ coords: [Int]) -> CGRect? {
            guard coords.count == 4, coords.allSatisfy({ (0...2622).contains($0) }),
                  coords[2] > coords[0], coords[3] > coords[1] else { return nil }
            let rect = CGRect(x: coords[0], y: coords[1], width: coords[2] - coords[0], height: coords[3] - coords[1])
            return CGRect(x: 0, y: 0, width: 1206, height: 2622).contains(rect) ? rect : nil
        }
    }

    private static func reviewDirectory(binding: String) -> URL? {
        guard binding.utf8.count == 64, binding.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let root = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"], root.hasPrefix("/")
        else { return nil }
        let directory = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent("realcoffee-generator-review-\(binding)", isDirectory: true)
        guard Darwin.mkdir(directory.path, 0o700) == 0 else { return nil }
        return directory
    }

    private static func readRecord(_ source: URL) throws -> PlaneRecord {
        let descriptor = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw CaptureFailure.transport }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              (1...65_536).contains(info.st_size), let bytes = try? file.read(upToCount: 65_537),
              bytes.count == Int(info.st_size) else { throw CaptureFailure.transport }
        if bytes.count <= 22 {
            let code = String(decoding: bytes, as: UTF8.self)
            if let location = GapLocation(rawValue: code) { throw location }
            let stage = bytes.count <= 9 ? CaptureFailure(rawValue: code) : nil
            throw stage ?? .transport
        }
        guard let record = try? JSONDecoder().decode(PlaneRecord.self, from: bytes) else { throw CaptureFailure.transport }
        return record
    }

    private func verifyReviewTransport(directory: URL, binding: String) throws {
        let path = directory.appendingPathComponent("synthetic")
        let host = [30, 900, 1000, 1020]
        let ink = [40, 920, 990, 1000]
        let list = [0, 300, 1206, 2000]
        let raster = Data(repeating: 0x5a, count: 45_000)
        let request: UInt64 = 0x108
        let prefix = "isolated-plane-v1:\(binding):8:slider:30:900:1000:1020:"
        let proof = prefix + Self.digest(Data(prefix.utf8) + raster)
        let witness = Self.digest(Data("\(request):\(proof):40:920:990:1000:0:300:1206:2000".utf8))
        let record = PlaneRecord(raster: raster, proof: proof, frame: host, ink: ink, list: list, witness: witness)
        let geometry = ReviewGeometry(frames: ["slider": ink, "slider-host": host], actions: [], actionIDs: [])

        XCTAssertNil(try? Self.readRecord(path))
        try JSONEncoder().encode(record).write(to: path)
        let decoded = try Self.readRecord(path)
        let valid = try ControlPixels(decoded, key: "slider", binding: binding, request: request, length: 8, geometry: geometry)
        XCTAssertTrue(valid.raster == raster)
        for stale in [UInt64(8), 0x208, 0x180] {
            XCTAssertNil(try? ControlPixels(decoded, key: "slider", binding: binding, request: stale,
                                            length: 8, geometry: geometry))
        }
        let shifted = ReviewGeometry(frames: ["slider": ink, "slider-host": [31, 900, 1000, 1020]], actions: [], actionIDs: [])
        XCTAssertThrowsError(try ControlPixels(decoded, key: "slider", binding: binding, request: request, length: 8, geometry: shifted)) {
            XCTAssertEqual($0 as? CaptureFailure, .axBinding)
        }
        for (key, length) in [("stepper", 8), ("slider", 128)] {
            XCTAssertNil(try? ControlPixels(decoded, key: key, binding: binding, request: request, length: length, geometry: geometry))
        }
        for altered in [
            PlaneRecord(raster: Data([0x5b]), proof: proof, frame: host, ink: ink, list: list, witness: witness),
            PlaneRecord(raster: raster, proof: proof, frame: host, ink: ink, list: [0, 301, 1206, 2000], witness: witness),
            PlaneRecord(raster: raster, proof: proof, frame: host, ink: [40, 920, 990, 1021], list: list, witness: witness),
        ] {
            XCTAssertNil(try? ControlPixels(altered, key: "slider", binding: binding, request: request, length: 8, geometry: geometry))
        }
        try Data(count: 65_537).write(to: path)
        XCTAssertNil(try? Self.readRecord(path))
        for (payload, stage) in [
            ("preflight", CaptureFailure.preflight), ("hit", .hit), ("synthetic", .synthetic),
            ("isolate", .isolate), ("traits", .traits), ("encode", .encode),
            ("empty", .empty), ("overflow", .overflow), ("ink", .ink), ("private", .transport),
            ("blanks", .blanks), ("omission", .omission), ("live-mark", .liveMark), ("live-gap", .liveGap),
            ("live", .transport), ("live-gap private", .transport),
            ("live-gap-host-edge\n", .transport), ("live-gap-outside-host 128", .transport),
        ] {
            try Data(payload.utf8).write(to: path)
            XCTAssertThrowsError(try Self.readRecord(path)) { error in
                XCTAssertEqual(error as? CaptureFailure, stage)
            }
        }
        for gap in GapLocation.allCases {
            try Data(gap.rawValue.utf8).write(to: path)
            XCTAssertThrowsError(try Self.readRecord(path)) { error in
                XCTAssertEqual(error as? GapLocation, gap)
            }
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func nativePixels(_ rect: CGRect) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: 3, y: 3)).integral
    }

    private static func markerHost(_ anchor: CGRect, _ corner: CGRect) -> CGRect? {
        let markerSize = CGSize(width: 1, height: 1)
        guard anchor.size == markerSize, corner.size == markerSize else { return nil }
        let pixels = [anchor.minX, anchor.minY, corner.minX, corner.minY].map { 3 * $0 }
        let rounded = pixels.map { $0.rounded() }
        guard zip(pixels, rounded).allSatisfy({ abs($0.0 - $0.1) < 1e-9 }) else { return nil }
        let left = rounded[0]
        let top = rounded[1]
        let right = rounded[2] + 3
        let bottom = rounded[3] + 3
        guard right - left >= 6, bottom - top >= 6 else { return nil }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    @MainActor
    private func readPlane(
        _ control: ReviewControl, at source: URL, binding: String, request: UInt64, length: Int, geometry: ReviewGeometry
    ) -> ControlPixels? {
        do {
            let record = try Self.readRecord(source)
            return try ControlPixels(record, key: control.rawValue, binding: binding, request: request,
                                     length: length, geometry: geometry)
        } catch let location as GapLocation {
            let endpoint = length == 8 ? "minimum" : "maximum"
            XCTContext.runActivity(named: "Generator review \(control.rawValue) \(endpoint) \(location.rawValue)") { _ in }
            return nil
        } catch {
            let stage = (error as? CaptureFailure) ?? .transport
            XCTContext.runActivity(named: "Generator review \(control.rawValue) \(stage.rawValue)") { _ in }
            return nil
        }
    }

    @MainActor
    private func requestPlanes(
        directory: URL, binding: String, length: Int, geometry: ReviewGeometry
    ) throws -> (stepper: ControlPixels, slider: ControlPixels)? {
        let name = "io.damao.realcoffee.generator-review.\(binding)"
        var token: Int32 = 0
        guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else { throw CaptureFailure.transport }
        defer {
            _ = notify_set_state(token, 0)
            _ = notify_cancel(token)
        }
        let nonce = UInt64.random(in: 1...(UInt64.max >> 8))
        let request = (nonce << 8) | UInt64(length)
        let stepper = directory.appendingPathComponent("\(request)-stepper")
        let slider = directory.appendingPathComponent("\(request)-slider")
        guard !FileManager.default.fileExists(atPath: stepper.path),
              !FileManager.default.fileExists(atPath: slider.path),
              notify_set_state(token, request) == NOTIFY_STATUS_OK,
              notify_post(name) == NOTIFY_STATUS_OK else { throw CaptureFailure.transport }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while ProcessInfo.processInfo.systemUptime < deadline {
            if FileManager.default.fileExists(atPath: stepper.path) && FileManager.default.fileExists(atPath: slider.path) {
                let stepperPixels = readPlane(.stepper, at: stepper, binding: binding, request: request,
                                              length: length, geometry: geometry)
                let sliderPixels = readPlane(.slider, at: slider, binding: binding, request: request,
                                             length: length, geometry: geometry)
                var current: UInt64 = 0
                guard let stepperPixels, let sliderPixels,
                      notify_get_state(token, &current) == NOTIFY_STATUS_OK, current == request,
                      ProcessInfo.processInfo.systemUptime <= deadline else { return nil }
                return (stepperPixels, sliderPixels)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw CaptureFailure.transport
    }

    @MainActor
    private func isolatedReview(length: Int, layout: PasswordLayout, binding: String?, directory: URL?) -> ReviewEndpoint? {
        guard let binding else { return nil }
        do {
            guard let directory else { throw CaptureFailure.transport }
            return try captureEndpoint(length: length, layout: layout, binding: binding, directory: directory)
        } catch {
            let stage = (error as? CaptureFailure) ?? .axGeometry
            XCTContext.runActivity(named: "Generator review \(stage.rawValue)") { _ in }
            return nil
        }
    }

    @MainActor
    private func captureEndpoint(length: Int, layout: PasswordLayout, binding: String, directory: URL) throws -> ReviewEndpoint? {
        try autoreleasepool {
            guard app.state == .runningForeground, app.launchArguments == ["-rcUITestFixture"],
                  app.launchEnvironment["RC_GENERATOR_REVIEW"] == binding,
                  layout.label == "Length: \(length)", layout.output.value.count == length,
                  length == 8 || length == 128 else { throw CaptureFailure.axGeometry }
            try verifyLiveSlider()
            let actions = try liveStepperActions(layout, length: length)
            let original = try GeneratorSnapshot(app)
            let before = try original.reviewGeometry(layout)
            guard before.actionIDs == actions else { throw CaptureFailure.axGeometry }
            guard let (stepper, slider) = try requestPlanes(directory: directory, binding: binding, length: length,
                                                           geometry: before) else { return nil }
            guard let restored = try? GeneratorSnapshot(app), let after = try? restored.reviewGeometry(layout),
                  before == after, app.state == .runningForeground,
                  (try? liveStepperActions(layout, length: length)) == actions else { throw CaptureFailure.axRestored }
            guard let first = original.reviewObstructions(slider: slider, stepper: stepper, stepperLabel: layout.label),
                  let last = restored.reviewObstructions(slider: slider, stepper: stepper, stepperLabel: layout.label),
                  first == last else { throw CaptureFailure.axObstructions }
            try verifyLiveSlider(failure: .axRestored)
            func exportFrames(_ geometry: ReviewGeometry) -> [String: [Int]] {
                var frames = geometry.frames
                frames["stepper"] = stepper.inkEdges
                frames["slider"] = slider.inkEdges
                return frames
            }
            return ReviewEndpoint(binding: binding, length: length, before: exportFrames(before), after: exportFrames(after),
                                  stepper: stepper, slider: slider)
        }
    }

    @MainActor
    private func verifyLiveSlider(failure: CaptureFailure = .axGeometry) throws {
        let sliders = app.sliders.matching(identifier: "generatorLengthSlider").allElementsBoundByAccessibilityElement
        guard sliders.count == 1, let slider = sliders.first, slider.identifier == "generatorLengthSlider",
              slider.isEnabled, slider.isHittable else { throw failure }
    }

    @MainActor
    private func liveStepperActions(_ layout: PasswordLayout, length: Int) throws -> [[String]] {
        let steppers = app.steppers.matching(identifier: "generatorLengthStepper").allElementsBoundByAccessibilityElement
        guard steppers.count == 1, let stepper = steppers.first, stepper.identifier == "generatorLengthStepper",
              stepper.label == layout.label else { throw CaptureFailure.axGeometry }
        let buttons = stepper.buttons.allElementsBoundByAccessibilityElement
        guard buttons.count == 2 else { throw CaptureFailure.axGeometry }
        let available = buttons[length == 8 ? 1 : 0]
        guard available.isEnabled, available.isHittable else { throw CaptureFailure.axGeometry }
        return buttons.map { [$0.identifier, $0.label] }
    }

    private func attachReview(_ low: ReviewEndpoint?, _ high: ReviewEndpoint?) throws {
        guard let low, let high else { return }
        let data = try JSONEncoder().encode([low, high])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "review-generator-\(Self.digest(data))"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attachScreenshot(_ name: String) {
        autoreleasepool {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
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

        private func markerFrame(_ id: String) throws -> CGRect {
            guard let matches = reviewMarkers[id], matches.count == 1, let marker = matches.first, marker.children.isEmpty,
                  frame.contains(marker.frame) else { throw CaptureFailure.axMarkers }
            return marker.frame
        }

        private func reviewHost(_ key: String) throws -> CGRect {
            let anchor = try markerFrame("generatorReviewProof-\(key)")
            let corner = try markerFrame("generatorReviewCorner-\(key)")
            guard let host = iOSGeneratorStableLayoutTests.markerHost(anchor, corner)
            else { throw CaptureFailure.axMarkers }
            return host
        }

        private func actionSnapshots(_ stepper: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] {
            stepper.children.flatMap { child in
                child.elementType == .button ? [child] : actionSnapshots(child)
            }
        }

        func reviewGeometry(_ layout: PasswordLayout) throws -> ReviewGeometry {
            let pixels = iOSGeneratorStableLayoutTests.nativePixels
            let screen = pixels(frame)
            let windows = reviewRoot.children.filter { $0.elementType == .window }
            guard screen == CGRect(x: 0, y: 0, width: 1206, height: 2622), screen == pixels(layout.output.appFrame),
                  windows.count == 1, windows.first.map({ pixels($0.frame) }) == screen, !blocksReview,
                  outputs.count == 1, buttons.count == 1, sliders.count == 1, steppers.count == 1,
                  let output = outputs.first, let button = buttons.first,
                  let slider = sliders.first, let stepper = steppers.first,
                  output.value as? String == layout.output.value, slider.identifier == "generatorLengthSlider",
                  stepper.identifier == "generatorLengthStepper", stepper.label == layout.label,
                  pixels(slider.frame) == pixels(layout.slider), pixels(stepper.frame) == pixels(layout.stepper)
            else { throw CaptureFailure.axGeometry }
            guard Set(reviewMarkers.keys) == Self.markerIDs else { throw CaptureFailure.axMarkers }
            let stepperHost = try reviewHost("stepper")
            let sliderHost = try reviewHost("slider")
            guard max(pixels(output.frame).maxY, pixels(button.frame).maxY) + 108 <= stepperHost.minY,
                  stepperHost.maxY <= sliderHost.minY else { throw CaptureFailure.axGeometry }
            let children = actionSnapshots(stepper)
            let actions = children.map { pixels($0.frame) }
            guard actions.count == 2, actions[0].maxX <= actions[1].minX,
                  actions.allSatisfy({ !$0.isEmpty && pixels(stepper.frame).contains($0) })
            else { throw CaptureFailure.axGeometry }
            let frames = ["screen": screen, "output": pixels(output.frame), "regenerate": pixels(button.frame),
                          "slider": pixels(slider.frame), "stepper": pixels(stepper.frame),
                          "slider-host": sliderHost, "stepper-host": stepperHost]
            guard frames.values.allSatisfy({ !$0.isEmpty && screen.contains($0) }) else { throw CaptureFailure.axGeometry }
            return ReviewGeometry(frames: frames.mapValues { rect in
                [rect.minX, rect.minY, rect.maxX, rect.maxY].map { Int($0) }
            }, actions: actions, actionIDs: children.map { [$0.identifier, $0.label] })
        }

        static func allowsEmptyContainer(
            _ bounds: CGRect, enclosing: CGRect, listChild: Bool, isOther: Bool, anonymous: Bool
        ) -> Bool {
            isOther && anonymous && !listChild && !enclosing.isEmpty && bounds == enclosing
        }

        static func overlapsInk(_ bounds: CGRect, stepper: CGRect, slider: CGRect) -> Bool {
            !bounds.intersection(stepper).isEmpty || !bounds.intersection(slider).isEmpty
        }

        static func provenBackdrop(
            _ bounds: CGRect, listChild: Bool, anonymous: Bool, stepperHost: CGRect, sliderHost: CGRect,
            parent: CGRect, listProof: CGRect?
        ) -> Bool {
            listChild && anonymous && parent == listProof && parent.contains(stepperHost) && parent.contains(sliderHost)
                && bounds.contains(stepperHost) && bounds.contains(sliderHost)
        }

        func reviewObstructions(slider: ControlPixels, stepper: ControlPixels, stepperLabel: String) -> CGRect? {
            var allowedLabels = 1
            var backdrop = CGRect.zero
            var backdropPath: [Int]?
            var locations = [String: [([Int], Int)]]()
            let controls = ["generatorLengthStepper", "generatorLengthSlider"]
            let pixels = iOSGeneratorStableLayoutTests.nativePixels
            let screen = pixels(frame)
            var pending = reviewRoot.children.enumerated().map { index, node in
                (node, screen, false, [index], screen, 0)
            }
            while let (element, enclosing, listChild, path, parentBounds, listDepth) = pending.popLast() {
                let type = element.elementType
                let id = element.identifier
                let bounds = pixels(element.frame)
                if (type == .slider && id == controls[1]) || (type == .stepper && id == controls[0]) {
                    locations[id, default: []].append((path, listDepth))
                    continue
                }
                if Self.markerIDs.contains(id) {
                    locations[id, default: []].append((path, listDepth))
                    continue
                }
                let overlaps = Self.overlapsInk(bounds, stepper: stepper.ink, slider: slider.ink)
                let children = element.children
                if !children.isEmpty {
                    let isControl = [.button, .slider, .stepper, .staticText, .textView, .image].contains(type)
                    if isControl && overlaps { return nil }
                    let list = type == .collectionView || type == .table
                    let childEnclosing = list || type == .cell ? bounds : enclosing
                    pending.append(contentsOf: children.enumerated().map { index, node in
                        (node, childEnclosing, list, path + [index], bounds, list ? path.count : listDepth)
                    })
                    continue
                }
                guard !bounds.isEmpty, overlaps else { continue }
                if type == .staticText, element.label == stepperLabel {
                    guard allowedLabels == 1, stepper.host.contains(bounds) else { return nil }
                    allowedLabels -= 1
                    continue
                }
                let anonymous = id.isEmpty && element.label.isEmpty && element.title.isEmpty && element.value == nil
                    && element.placeholderValue == nil && !element.isSelected
                if Self.provenBackdrop(bounds, listChild: listChild, anonymous: type == .other && anonymous,
                                       stepperHost: stepper.host, sliderHost: slider.host,
                                       parent: parentBounds.intersection(screen),
                                       listProof: slider.nativeList == stepper.nativeList ? slider.nativeList : nil) {
                    guard backdropPath == nil else { return nil }
                    backdrop = bounds
                    backdropPath = Array(path.dropLast())
                } else if !Self.allowsEmptyContainer(bounds, enclosing: enclosing, listChild: listChild,
                                                     isOther: type == .other, anonymous: anonymous) {
                    return nil
                }
            }
            if let backdropPath {
                for id in Set(controls).union(Self.markerIDs) {
                    guard let matches = locations[id], matches.count == 1, let (path, listDepth) = matches.first,
                          listDepth == backdropPath.count, path.starts(with: backdropPath) else { return nil }
                }
            }
            return backdrop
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
    private func verifyReviewObstructions() {
        let anchor = CGRect(x: 109.0 / 3, y: 122.0 / 3, width: 1, height: 1)
        let corner = CGRect(x: 611.0 / 3, y: 262.0 / 3, width: 1, height: 1)
        XCTAssertEqual(Self.markerHost(anchor, corner), CGRect(x: 109, y: 122, width: 505, height: 143))
        XCTAssertNil(Self.markerHost(anchor.offsetBy(dx: 0, dy: 0.1), corner))
        XCTAssertNil(Self.markerHost(anchor.insetBy(dx: 0.1, dy: 0), corner))
        XCTAssertNil(Self.markerHost(corner, anchor))
        let row = CGRect(x: 0, y: 100, width: 200, height: 60)
        let ink = CGRect(x: 20, y: 120, width: 160, height: 20)
        let padding = CGRect(x: 20, y: 145, width: 160, height: 10)
        let allows = GeneratorSnapshot.allowsEmptyContainer
        XCTAssertTrue(allows(row, row, false, true, true))
        XCTAssertFalse(allows(row.insetBy(dx: -10, dy: 0), row, true, true, true))
        XCTAssertFalse(allows(row, row, false, false, false))
        XCTAssertFalse(allows(row, row, false, true, false))
        XCTAssertFalse(allows(padding, row, false, true, true))

        let slider = row.offsetBy(dx: 0, dy: 80)
        let sliderInk = ink.offsetBy(dx: 0, dy: 80)
        XCTAssertFalse(GeneratorSnapshot.overlapsInk(padding, stepper: ink, slider: sliderInk))
        XCTAssertFalse(GeneratorSnapshot.overlapsInk(
            CGRect(x: 30, y: 90, width: 100, height: 30), stepper: ink, slider: sliderInk
        ))
        XCTAssertTrue(GeneratorSnapshot.overlapsInk(ink.offsetBy(dx: 0, dy: 1), stepper: ink, slider: sliderInk))

        let list = CGRect(x: 0, y: 80, width: 200, height: 280)
        let backdrop = row.union(slider).insetBy(dx: -5, dy: -5)
        func accepts(_ bounds: CGRect, listChild: Bool = true, anonymous: Bool = true, proof: CGRect?) -> Bool {
            GeneratorSnapshot.provenBackdrop(
                bounds, listChild: listChild, anonymous: anonymous, stepperHost: row, sliderHost: slider,
                parent: list, listProof: proof
            )
        }
        XCTAssertTrue(accepts(backdrop, proof: list))
        XCTAssertFalse(accepts(backdrop, proof: nil))
        XCTAssertFalse(accepts(backdrop, proof: list.offsetBy(dx: 1, dy: 0)))
        XCTAssertFalse(accepts(backdrop, listChild: false, proof: list))
        XCTAssertFalse(accepts(backdrop, anonymous: false, proof: list))
        XCTAssertFalse(accepts(row, proof: list))
        XCTAssertFalse(accepts(ink.union(sliderInk), proof: list))
    }

    @MainActor
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() async throws {
        let reviewBinding = ProcessInfo.processInfo.environment["RC_GENERATOR_REVIEW"]
        let directory = reviewBinding.flatMap { Self.reviewDirectory(binding: $0) }
        defer {
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
        if reviewBinding != nil { verifyReviewObstructions() }
        if let directory, let reviewBinding {
            do {
                try verifyReviewTransport(directory: directory, binding: reviewBinding)
            } catch {
                XCTFail("Generator capture transport regression could not be staged")
            }
        }
        try await launchGenerator("length controls", reviewBinding: reviewBinding)
        let controls = try lengthControls()
        recordPhase("length minimum")
        let minimum = try setLength(8, from: controls)
        let short = minimum.offsets
        recordPhase("length capture-8")
        attachScreenshot("generator-length-8")
        let low = isolatedReview(length: 8, layout: minimum, binding: reviewBinding, directory: directory)

        recordPhase("length maximum")
        var layout = try setLength(128, from: minimum)
        let long = layout.offsets
        recordPhase("length capture-128")
        attachScreenshot("generator-length-max")
        let high = isolatedReview(length: 128, layout: layout, binding: reviewBinding, directory: directory)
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
    func testPassphraseControlsStayPutAcrossRegenerations() async throws {
        try await launchGenerator("passphrase controls")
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
    func testSliderPositionHoldsWhileTheSliderIsDragged() async throws {
        try await launchGenerator("slider controls")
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
