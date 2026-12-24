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
        case surfaceRow = "surface-row"
        case surfaceVisibility = "surface-visibility"
        case surfaceHit = "surface-hit"
        case surfaceLayerFixtures = "surface-layer-fixtures"
        case surfaceList = "surface-list"
        case surfaceListBounds = "surface-list-bounds"
        case surfaceLayers = "surface-layers"
        case raster
        case surfaceVisual = "surface-visual"
        case surfaceStepperRange = "surface-stepper-range"
        case channel = "capture-channel"
        case snapshot = "ax-snapshot"
        case liveSliderIdentity = "live-slider-identity"
        case liveSliderHit = "live-slider-hit"
        case liveStepperIdentity = "live-stepper-identity"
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
        case modalObstruction = "ax-obstruction-modal"
        case branchObstruction = "ax-obstruction-branch-control"
        case leafObstruction = "ax-obstruction-leaf-control"
        case leafIdentityObstruction = "ax-obstruction-leaf-identity"
        case leafFrameObstruction = "ax-obstruction-leaf-frame"
        case labelFrameObstruction = "ax-obstruction-label-frame"
        case duplicateLabelObstruction = "ax-obstruction-label-duplicate"
        case response = "proof-response"
        case proofFormat = "proof-format"
        case transport = "proof-transport"
        case request = "proof-request"
        case binding = "proof-binding"
        case proofBounds = "proof-bounds"
        case payload = "proof-payload"
        case unstable

        var isSurfaceCheck: Bool {
            switch self {
            case .surfaceHit, .surfaceLayerFixtures, .surfaceList, .surfaceListBounds, .surfaceVisibility,
                 .surfaceStepperRange, .surfaceVisual, .raster:
                return true
            default:
                return false
            }
        }

        init?(surfaceStage: Substring) {
            guard let code = Self(rawValue: String(surfaceStage)) else { return nil }
            switch code {
            case .appVisibility, .foreignWindow, .surfaceBounds, .surfaceRow, .transport:
                self = code
            default:
                return nil
            }
        }
    }

    private struct CaptureFailures: Error {
        let codes: [CaptureFailure]
    }

    private enum ProofResponse: Equatable {
        case proof(String)
        case overflow(host: CGRect, ink: CGRect)
        case failure(CaptureFailure)
        case rejections([CaptureFailure], layers: [String])

        private static let layerReasons: [Character: String] = [
            "i": "branch-identity", "p": "branch-placement", "g": "branch-geometry", "a": "branch-animation",
            "v": "branch-visibility", "m": "branch-mask", "f": "branch-filter", "r": "branch-rasterization",
            "s": "branch-subclass", "c": "branch-clip", "b": "branch-border",
            "I": "sibling-identity", "G": "sibling-geometry", "A": "sibling-animation", "F": "sibling-filter",
            "R": "sibling-rasterization", "H": "sibling-shadow", "S": "sibling-subclass", "U": "sibling-unbounded-subclass",
            "C": "sibling-contents", "X": "sibling-unbounded-contents", "B": "sibling-background", "D": "sibling-border",
            "P": "sibling-shape", "Q": "sibling-shape-geometry", "N": "sibling-display",
        ]

        init(value: Any?, request: UInt64) {
            guard let value = value as? String, value.utf8.count <= 320 else {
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
            let edges = response.split(separator: ":", omittingEmptySubsequences: false)
            if edges.count == 9, edges[0] == "ink-overflow",
               let host = Self.rect(edges[1..<5]), let ink = Self.rect(edges[5..<9]) {
                self = .overflow(host: host, ink: ink)
            } else if edges.first == "surface-reject" {
                self = Self.rejectionReport(edges) ?? .failure(.response)
            } else if let failure = CaptureFailure(surfaceStage: response) {
                self = .failure(failure)
            } else {
                self = .proof(String(response))
            }
        }

        private static func rejectionReport(_ fields: [Substring]) -> Self? {
            guard fields.count == 4 || fields.count == 7 else { return nil }
            let names = fields[1].isEmpty ? [] : fields[1].split(separator: ",", omittingEmptySubsequences: false)
            var codes = names.compactMap { CaptureFailure(rawValue: String($0)) }
            guard codes.count == names.count, Set(codes).count == codes.count, codes.allSatisfy(\.isSurfaceCheck)
            else { return nil }
            let trees = ["model", "presentation"]
            var layers = [String]()
            for (tree, flags) in zip(trees, fields[2...3]) {
                guard Set(flags).count == flags.count else { return nil }
                for flag in flags {
                    guard let reason = layerReasons[flag] else { return nil }
                    layers.append("surface-\(tree)-\(reason)")
                }
            }
            if !layers.isEmpty { codes.append(.surfaceLayers) }
            guard !codes.isEmpty else { return nil }
            if fields.count == 7 {
                let outcomes = Array(fields[4])
                guard outcomes.count == trees.count else { return nil }
                for (index, tree) in trees.enumerated() {
                    guard let diagnostics = treeDiagnostics(tree, outcome: outcomes[index], sites: fields[5 + index])
                    else { return nil }
                    layers.append(contentsOf: diagnostics)
                }
            }
            return .rejections(codes, layers: layers)
        }

        private static func treeDiagnostics(_ tree: String, outcome: Character, sites: Substring) -> [String]? {
            let outcomes: [Character: String] = ["m": "equal", "d": "different", "u": "unavailable"]
            let locations: [Character: String] = ["s": "same-cell", "r": "other-cell", "d": "reusable-view", "n": "unidentified"]
            let intersections: [Character: String] = ["o": "overlap", "d": "disjoint", "u": "unknown"]
            guard let result = outcomes[outcome] else { return nil }
            var diagnostics = ["surface-\(tree)-window-\(result)"]
            let flags = sites.isEmpty ? [] : sites.split(separator: ",", omittingEmptySubsequences: false)
            guard Set(flags).count == flags.count else { return nil }
            for flag in flags {
                guard flag.count == 2, let first = flag.first, let last = flag.last,
                      let location = locations[first], let intersection = intersections[last]
                else { return nil }
                diagnostics.append("surface-\(tree)-sibling-site-\(location)-bounds-\(intersection)")
            }
            return diagnostics
        }

        static func rect(_ fields: ArraySlice<Substring>) -> CGRect? {
            guard fields.count == 4 else { return nil }
            let edges = fields.compactMap { Int($0) }
            guard edges.count == 4, edges[0] >= 0, edges[1] >= 0,
                  edges[0] < edges[2], edges[1] < edges[3], edges[2] <= 1206, edges[3] <= 2622
            else { return nil }
            return CGRect(x: edges[0], y: edges[1], width: edges[2] - edges[0], height: edges[3] - edges[1])
        }

        func verifiedValue() throws -> String {
            switch self {
            case let .proof(value): return value
            case .overflow: throw CaptureFailure.surfaceVisual
            case let .failure(code): throw code
            case let .rejections(codes, _): throw codes.first ?? CaptureFailure.response
            }
        }
    }

    private static func nativePixels(_ frame: CGRect) -> CGRect {
        frame.applying(CGAffineTransform(scaleX: 3, y: 3)).integral
    }

    private static func edges(_ frame: CGRect) -> [Int] {
        [Int(frame.minX), Int(frame.minY), Int(frame.maxX), Int(frame.maxY)]
    }

    private struct AXLocation {
        let path: [Int]
        let cellDepth: Int
        let listDepth: Int

        func relation(to target: AXLocation?) -> String {
            guard let target else { return "unknown" }
            if path.dropLast() == target.path.dropLast() { return "sibling" }
            let shared = zip(path, target.path).prefix { $0.0 == $0.1 }.count
            if cellDepth > 0, shared == cellDepth { return "cell" }
            if listDepth > 0, shared == listDepth { return "list" }
            if shared > 1 { return "branch" }
            return shared == 1 ? "window" : "separate"
        }
    }

    private struct RejectedLeaf {
        static let limit = 8
        let bounds: CGRect
        let failure: CaptureFailure
        let location: AXLocation
        let parentType: XCUIElement.ElementType
        let parentBounds: CGRect
        let enclosing: CGRect

        private var parent: String {
            switch parentType {
            case .window: return "window"
            case .cell: return "cell"
            case .collectionView, .table: return "list"
            case .other: return "other"
            default: return "element"
            }
        }

        static func relation(_ bounds: CGRect, to region: CGRect?) -> String {
            guard let region, !region.isEmpty else { return "unknown" }
            if bounds == region { return "equal" }
            if region.contains(bounds) { return "inside" }
            if bounds.contains(region) { return "contains" }
            if bounds.maxY <= region.minY { return "above" }
            if bounds.minY >= region.maxY { return "below" }
            if bounds.maxX <= region.minX || bounds.minX >= region.maxX { return "beside" }
            if bounds.minY < region.minY && bounds.maxY > region.maxY { return "vertical" }
            if bounds.minY < region.minY { return "top" }
            if bounds.maxY > region.maxY { return "bottom" }
            return "side"
        }

        func code(control: AXLocation?, marker: AXLocation?) -> String {
            let frameRelation = Self.relation(bounds, to: parentBounds)
            let enclosingRelation = Self.relation(bounds, to: enclosing)
            let controlRelation = location.relation(to: control)
            let markerRelation = location.relation(to: marker)
            let ancestry = "parent-\(parent)-\(frameRelation)_enclosing-\(enclosingRelation)"
            return "\(failure.rawValue)_\(ancestry)_control-\(controlRelation)_marker-\(markerRelation)"
        }
    }

    private struct LeafDiagnostic: Equatable {
        let slot: Int
        let key: String
        let bounds: CGRect
        let code: String
    }

    private struct ReviewGeometry: Equatable {
        let frames: [String: CGRect]
        let proofs: [String: ProofResponse]
        let actions: [CGRect]
        let actionIDs: [[String]]

        func pixelFrames(stepper: ControlPixels, slider: ControlPixels) -> [String: [Int]] {
            var visual = frames
            visual["stepper"] = stepper.ink
            visual["slider"] = slider.ink
            return visual.mapValues(iOSGeneratorStableLayoutTests.edges)
        }
    }

    private struct CheckedSnapshot {
        let geometry: ReviewGeometry
        let stepper: ControlPixels
        let slider: ControlPixels
        let backdrop: CGRect?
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
        let host: CGRect
        let ink: CGRect
        let nativeList: CGRect

        private enum CodingKeys: String, CodingKey {
            case raster, proof, axProof
        }

        init(key: String, response: ProofResponse?, binding: String, length: Int, source: URL) throws {
            guard let response else { throw CaptureFailure.response }
            let value = try response.verifiedValue()
            let identity = "isolated-v2:\(binding):\(length):\(key):"
            guard value.hasPrefix(identity) else { throw CaptureFailure.binding }
            let fields = value.dropFirst(identity.count).split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 14, fields[4].utf8.count == 64, fields[13].utf8.count == 64
            else { throw CaptureFailure.proofFormat }
            guard let host = ProofResponse.rect(fields[0..<4]), let ink = ProofResponse.rect(fields[5..<9]),
                  let list = ProofResponse.rect(fields[9..<13]), list.contains(host)
            else { throw CaptureFailure.proofBounds }
            let hostCoordinates = fields[0..<4].joined(separator: ":")
            let prefix = "\(identity)\(hostCoordinates):"
            let proof = prefix + String(fields[4])
            let coordinates = fields[5..<9].joined(separator: ":")
            let listCoordinates = fields[9..<13].joined(separator: ":")
            guard fields[13] == iOSGeneratorStableLayoutTests.digest(Data("\(proof):\(coordinates):\(listCoordinates)".utf8))
            else { throw CaptureFailure.payload }
            let raster = try Self.readRaster(source)
            guard fields[4] == iOSGeneratorStableLayoutTests.digest(Data(prefix.utf8) + raster)
            else { throw CaptureFailure.payload }
            let envelope = "ui-ax-v1:\(coordinates):\(hostCoordinates):\(proof):"
            self.raster = raster
            self.proof = proof
            self.host = host
            self.ink = ink
            nativeList = list
            axProof = iOSGeneratorStableLayoutTests.digest(Data(envelope.utf8) + raster)
        }

        private static func readRaster(_ source: URL) throws -> Data {
            let descriptor = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard descriptor >= 0 else { throw CaptureFailure.transport }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  (1...45_000).contains(info.st_size), let bytes = try? file.read(upToCount: 45_001),
                  bytes.count == Int(info.st_size) else { throw CaptureFailure.transport }
            return bytes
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

    private func verifyReviewTransport(in directory: URL, binding: String) throws {
        let request: UInt64 = 0
        let source = directory.appendingPathComponent("transport-test")
        defer { try? FileManager.default.removeItem(at: source) }
        let raster = Data(repeating: 0x5a, count: 45_000)
        let prefix = "isolated-v2:\(binding):8:slider:30:900:1000:1020:"
        let proof = prefix + Self.digest(Data(prefix.utf8) + raster)
        let ink = "40:920:990:1000"
        let list = "0:300:1206:2000"
        let witness = Self.digest(Data("\(proof):\(ink):\(list)".utf8))
        let value = "\(request):\(proof):\(ink):\(list):\(witness)"

        func decode(_ input: String? = nil, sequence: UInt64? = nil) throws -> ControlPixels {
            let response = ProofResponse(value: input ?? value, request: sequence ?? request)
            return try ControlPixels(key: "slider", response: response, binding: binding, length: 8, source: source)
        }

        func reject(_ expected: CaptureFailure, _ check: () throws -> ControlPixels) {
            do {
                _ = try check()
                XCTFail("Unexpected generator proof acceptance")
            } catch let failure as CaptureFailure {
                XCTAssertEqual(failure, expected)
            } catch {
                XCTFail("Unexpected generator proof error")
            }
        }

        reject(.transport) { try decode() }
        try raster.write(to: source)
        XCTAssertTrue(try decode().raster == raster)
        let report = "\(request):surface-reject:surface-hit,surface-list-bounds:Sc:Im"
        XCTAssertTrue(ProofResponse(value: report, request: request) == .rejections(
            [.surfaceHit, .surfaceListBounds, .surfaceLayers], layers: [
                "surface-model-sibling-subclass", "surface-model-branch-clip",
                "surface-presentation-sibling-identity", "surface-presentation-branch-mask",
            ]
        ))
        reject(.surfaceHit) { try decode(report) }
        reject(.surfaceLayers) { try decode("\(request):surface-reject:::I") }
        let visibility = "\(request):surface-reject:surface-visual:F:U:dm:rd:so,nu"
        XCTAssertEqual(ProofResponse(value: visibility, request: request), .rejections(
            [.surfaceVisual, .surfaceLayers], layers: [
                "surface-model-sibling-filter", "surface-presentation-sibling-unbounded-subclass",
                "surface-model-window-different", "surface-model-sibling-site-other-cell-bounds-disjoint",
                "surface-presentation-window-equal", "surface-presentation-sibling-site-same-cell-bounds-overlap",
                "surface-presentation-sibling-site-unidentified-bounds-unknown",
            ]
        ))
        reject(.surfaceVisual) { try decode(visibility) }
        reject(.surfaceLayers) { try decode("\(request):surface-reject::F::mu:dd:") }
        for invalid in ["F:U:dz:rd:so", "F:U:dm:rd,rd:so", "F:U:dm:private:so", "::mm::"] {
            reject(.response) { try decode("\(request):surface-reject::\(invalid)") }
        }
        for invalid in ["::", "::z", "::II", "surface-hit,surface-hit::", "proof-binding::", "surface-hit,::"] {
            reject(.response) { try decode("\(request):surface-reject:\(invalid)") }
        }
        reject(.binding) { try decode("\(request):surface-model-private") }
        reject(.request) { try decode(sequence: 1) }
        reject(.proofFormat) { try decode("\(request):\(proof):\(ink)") }
        reject(.proofBounds) { try decode("\(request):\(proof):40:920:990:9999:\(list):\(witness)") }
        reject(.payload) { try decode("\(request):\(proof):\(ink):0:301:1206:2000:\(witness)") }
        try Data(repeating: 0x5b, count: raster.count).write(to: source)
        reject(.payload) { try decode() }
        try Data(repeating: 0x5a, count: raster.count + 1).write(to: source)
        reject(.transport) { try decode() }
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
    private func isolatedReview(
        length: Int, layout: PasswordLayout, directory: URL?
    ) -> Result<ReviewEndpoint, CaptureFailures> {
        autoreleasepool {
            var failures = Set<CaptureFailure>()

            @MainActor
            func report(_ stage: String) {
                XCTContext.runActivity(named: "Generator capture \(length) \(stage)") { _ in }
            }

            @MainActor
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
            guard let directory else {
                failures.insert(.transport)
                return rejected()
            }
            guard app.state == .runningForeground else {
                failures.insert(.appVisibility)
                return rejected()
            }
            @MainActor
            func diagnose(_ key: String, _ source: String, _ inner: CGRect, _ host: CGRect) {
                for (edge, delta) in [("left", host.minX - inner.minX), ("top", host.minY - inner.minY),
                                      ("right", inner.maxX - host.maxX), ("bottom", inner.maxY - host.maxY)] where delta > 0 {
                    let size: String
                    switch delta {
                    case ...1: size = "1px"
                    case ...3: size = "2to3px"
                    case ...12: size = "4to12px"
                    default: size = "over12px"
                    }
                    report("\(key)-\(source)-host-\(edge)-\(size)")
                }
            }

            @MainActor
            func inspectControl(_ key: String, _ geometry: ReviewGeometry, request: UInt64) -> ControlPixels? {
                if let hit = geometry.frames[key], let host = geometry.frames["\(key)-host"] {
                    diagnose(key, "hit", hit, host)
                    if key == "stepper", !host.contains(hit) { failures.insert(.containment) }
                }
                let response = geometry.proofs[key]
                if case let .overflow(host, ink)? = response { diagnose(key, "ink", ink, host) }
                if case let .rejections(codes, layers)? = response {
                    failures.formUnion(codes)
                    for stage in codes.map(\.rawValue) + layers { report("\(key)-\(stage)") }
                    return nil
                }
                let source = directory.appendingPathComponent("\(request)-\(key)")
                guard let pixels = inspect({
                    try ControlPixels(key: key, response: response, binding: binding, length: length, source: source)
                }) else { return nil }
                report("\(key)-proof-verified")
                if geometry.frames["\(key)-host"] != pixels.host {
                    if let marker = geometry.frames["\(key)-host"] {
                        diagnose(key, "marker", marker, pixels.host)
                        diagnose(key, "proof", pixels.host, marker)
                    }
                    failures.insert(.proofBounds)
                }
                if !pixels.host.contains(pixels.ink) {
                    diagnose(key, "ink", pixels.ink, pixels.host)
                    failures.insert(.containment)
                }
                if let hit = geometry.frames[key], !pixels.ink.contains(CGPoint(x: hit.midX, y: hit.midY)) {
                    failures.insert(.containment)
                }
                if key == "stepper" && geometry.actions.contains(where: {
                    !pixels.ink.contains(CGPoint(x: $0.midX, y: $0.midY))
                }) {
                    failures.insert(.liveStepperActionFrame)
                }
                return pixels
            }

            @MainActor
            func inspectSnapshot(_ request: UInt64) -> CheckedSnapshot? {
                guard let snapshot = inspect({ try reviewSnapshot(binding: binding, request: request) }) else { return nil }
                let geometry = snapshot.reviewGeometry(layout, request: request, failures: &failures)
                let verifiedStepper = inspectControl("stepper", geometry, request: request)
                let verifiedSlider = inspectControl("slider", geometry, request: request)
                guard let stepper = verifiedStepper, let slider = verifiedSlider,
                      stepper.host == geometry.frames["stepper-host"], slider.host == geometry.frames["slider-host"],
                      stepper.host.contains(stepper.ink), slider.host.contains(slider.ink)
                else { return nil }
                var leaves = [LeafDiagnostic]()
                var leafOverflow = false
                var backdrop: CGRect?
                let obstructions = snapshot.reviewObstructions(
                    slider: slider, stepper: stepper, stepperLabel: layout.label,
                    leaves: &leaves, leafOverflow: &leafOverflow, backdrop: &backdrop
                )
                if !obstructions.isEmpty {
                    failures.insert(.obstruction)
                    failures.formUnion(obstructions)
                } else if !snapshot.blocksReview {
                    report("ax-obstruction-clear")
                }
                let phase = request.isMultiple(of: 2) ? "after" : "before"
                if leafOverflow { report("ax-leaf-\(phase)-overflow") }
                for leaf in leaves {
                    let proof = leaf.key == "stepper" ? stepper : slider
                    let host = RejectedLeaf.relation(leaf.bounds, to: proof.host)
                    let ink = RejectedLeaf.relation(leaf.bounds, to: proof.ink)
                    report("ax-leaf-\(phase)-\(leaf.slot)-\(leaf.key)_\(leaf.code)_host-\(host)_ink-\(ink)")
                }
                return CheckedSnapshot(geometry: geometry, stepper: stepper, slider: slider, backdrop: backdrop)
            }

            inspect { try verifyLiveSlider() }
            let actionsBefore = inspect { try liveStepperActions(layout, length: length) }
            let first: UInt64 = length == 8 ? 1 : 3
            let before = inspectSnapshot(first)
            let after = inspectSnapshot(first + 1)
            if app.state == .runningForeground {
                inspect { try verifyLiveSlider() }
                let actionsAfter = inspect { try liveStepperActions(layout, length: length) }
                if let actionsBefore, let actionsAfter, actionsBefore != actionsAfter {
                    failures.insert(.liveStepperActionUnstable)
                }
                if let after, let actionsAfter, after.geometry.actionIDs != actionsAfter {
                    failures.insert(.liveStepperActions)
                }
            } else {
                failures.insert(.appVisibility)
            }
            if let before, let after, before.geometry != after.geometry || before.backdrop != after.backdrop {
                failures.insert(.unstable)
            }
            if let before, let actionsBefore, before.geometry.actionIDs != actionsBefore {
                failures.insert(.liveStepperActions)
            }
            guard failures.isEmpty, let before, let after else { return rejected() }
            report("captured")
            return .success(ReviewEndpoint(
                binding: binding, length: length,
                before: before.geometry.pixelFrames(stepper: before.stepper, slider: before.slider),
                after: after.geometry.pixelFrames(stepper: after.stepper, slider: after.slider),
                stepper: before.stepper, slider: before.slider
            ))
        }
    }

    @MainActor
    private func reviewSnapshot(binding: String, request: UInt64) throws -> GeneratorSnapshot {
        let name = "io.damao.realcoffee.generator-review.\(binding)"
        var token: Int32 = 0
        guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else { throw CaptureFailure.channel }
        defer { _ = notify_cancel(token) }
        guard notify_set_state(token, request) == NOTIFY_STATUS_OK else { throw CaptureFailure.channel }
        let snapshot = try? GeneratorSnapshot(app)
        guard notify_set_state(token, 0) == NOTIFY_STATUS_OK else { throw CaptureFailure.channel }
        guard let snapshot else { throw CaptureFailure.snapshot }
        return snapshot
    }

    @MainActor
    private func verifyLiveSlider() throws {
        let sliders = app.sliders.matching(identifier: "generatorLengthSlider").allElementsBoundByAccessibilityElement
        guard sliders.count == 1, let slider = sliders.first, slider.identifier == "generatorLengthSlider"
        else { throw CaptureFailure.liveSliderIdentity }
        guard slider.isEnabled, slider.isHittable else { throw CaptureFailure.liveSliderHit }
    }

    @MainActor
    private func liveStepperActions(_ layout: PasswordLayout, length: Int) throws -> [[String]] {
        let steppers = app.steppers.matching(identifier: "generatorLengthStepper").allElementsBoundByAccessibilityElement
        guard steppers.count == 1, let stepper = steppers.first, stepper.identifier == "generatorLengthStepper"
        else { throw CaptureFailure.liveStepperIdentity }
        guard stepper.label == layout.label else { throw CaptureFailure.liveStepperLabel }
        let buttons = stepper.buttons.allElementsBoundByAccessibilityElement
        guard buttons.count == 2 else { throw CaptureFailure.liveStepperActions }
        let availableAction = buttons[length == 8 ? 1 : 0]
        guard availableAction.isEnabled else { throw CaptureFailure.liveStepperActionState }
        guard availableAction.isHittable else { throw CaptureFailure.liveStepperActionHit }
        return buttons.map { [$0.identifier, $0.label] }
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

        private func reviewHost(_ key: String) throws -> CGRect {
            let anchor = iOSGeneratorStableLayoutTests.nativePixels(try marker("generatorReviewProof-\(key)").frame)
            let corner = iOSGeneratorStableLayoutTests.nativePixels(try marker("generatorReviewCorner-\(key)").frame)
            guard anchor.maxX <= corner.minX, anchor.maxY <= corner.minY else { throw CaptureFailure.markerFrame }
            return anchor.union(corner)
        }

        private func actionSnapshots(_ stepper: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] {
            stepper.children.flatMap { child in
                child.elementType == .button ? [child] : actionSnapshots(child)
            }
        }

        func reviewGeometry(_ layout: PasswordLayout, request: UInt64, failures: inout Set<CaptureFailure>) -> ReviewGeometry {
            let pixels = iOSGeneratorStableLayoutTests.nativePixels
            let screen = pixels(frame)
            var frames = ["screen": screen]
            var proofs = [String: ProofResponse]()
            var actions = [CGRect]()
            var actionIDs = [[String]]()
            if screen != CGRect(x: 0, y: 0, width: 1206, height: 2622) || screen != pixels(layout.output.appFrame) {
                failures.insert(.bounds)
            }
            let windows = reviewRoot.children.filter { $0.elementType == .window }
            if windows.count != 1 || windows.first.map({ pixels($0.frame) }) != screen { failures.insert(.foreignWindow) }
            if blocksReview {
                failures.insert(.obstruction)
                failures.insert(.modalObstruction)
            }
            if Set(reviewMarkers.keys) != Self.markerIDs { failures.insert(.markers) }

            func unique(_ elements: [any XCUIElementSnapshot], _ failure: CaptureFailure) -> (any XCUIElementSnapshot)? {
                if elements.count == 1 { return elements.first }
                failures.insert(failure)
                return nil
            }

            func record(_ key: String, _ frame: CGRect, _ failure: CaptureFailure, expected: CGRect? = nil) {
                let rect = pixels(frame)
                if frame.isEmpty || !screen.contains(rect) {
                    failures.insert(failure)
                    return
                }
                if let expected, pixels(expected) != rect { failures.insert(failure) }
                frames[key] = rect
            }

            if let output = unique(outputs, .outputIdentity) {
                if output.value as? String != layout.output.value { failures.insert(.outputValue) }
                record("output", output.frame, .outputSeparation)
            }
            if let button = unique(buttons, .regenerateIdentity) {
                record("regenerate", button.frame, .regenerateFrame)
            }

            if let slider = unique(sliders, .sliderIdentity) {
                if slider.identifier != "generatorLengthSlider" { failures.insert(.sliderIdentity) }
                record("slider", slider.frame, .sliderFrame, expected: layout.slider)
            }
            if let stepper = unique(steppers, .stepperIdentity) {
                if stepper.identifier != "generatorLengthStepper" { failures.insert(.stepperIdentity) }
                if stepper.label != layout.label { failures.insert(.stepperLabel) }
                record("stepper", stepper.frame, .stepperFrame, expected: layout.stepper)
                let children = actionSnapshots(stepper)
                actions = children.map { pixels($0.frame) }
                actionIDs = children.map { [$0.identifier, $0.label] }
                if children.count != 2 || children[0].frame.maxX > children[1].frame.minX || actions.contains(where: {
                    $0.isEmpty || !pixels(stepper.frame).contains($0)
                }) {
                    failures.insert(.liveStepperActionFrame)
                }
            }

            for key in ["slider", "stepper"] {
                if let anchors = reviewMarkers["generatorReviewProof-\(key)"], anchors.count == 1 {
                    proofs[key] = ProofResponse(value: anchors[0].value, request: request)
                }
                do {
                    frames["\(key)-host"] = try reviewHost(key)
                } catch let failure as CaptureFailure {
                    failures.insert(failure)
                } catch {
                    failures.insert(.hostFrame)
                }
            }
            if let stepper = frames["stepper-host"], let slider = frames["slider-host"] {
                if !screen.contains(stepper) || !screen.contains(slider) { failures.insert(.hostFrame) }
                if let output = frames["output"], let button = frames["regenerate"],
                   max(output.maxY, button.maxY) + 108 > stepper.minY { failures.insert(.outputSeparation) }
                if stepper.maxY > slider.minY { failures.insert(.hostOverlap) }
            }
            return ReviewGeometry(frames: frames, proofs: proofs, actions: actions, actionIDs: actionIDs)
        }

        static func leafFailure(
            _ bounds: CGRect, enclosing: CGRect, listChild: Bool, isOther: Bool, anonymous: Bool
        ) -> CaptureFailure? {
            guard isOther else { return .leafObstruction }
            guard anonymous else { return .leafIdentityObstruction }
            let listBackdrop = listChild && bounds.contains(enclosing) && bounds.midX == enclosing.midX
            guard !enclosing.isEmpty, bounds == enclosing || listBackdrop else { return .leafFrameObstruction }
            return nil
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

        func reviewObstructions(
            slider: ControlPixels, stepper: ControlPixels, stepperLabel: String,
            leaves: inout [LeafDiagnostic], leafOverflow: inout Bool, backdrop: inout CGRect?
        ) -> Set<CaptureFailure> {
            var failures = Set<CaptureFailure>()
            var allowedLabels = 1
            var rejected = [RejectedLeaf]()
            var backdropPath: [Int]?
            var locations = [String: [AXLocation]]()
            let controls = [("stepper", "generatorLengthStepper"), ("slider", "generatorLengthSlider")]
            let pixels = iOSGeneratorStableLayoutTests.nativePixels
            let screen = pixels(frame)
            var pending = reviewRoot.children.enumerated().map { index, node in
                (node, screen, false, AXLocation(path: [index], cellDepth: 0, listDepth: 0), reviewRoot.elementType, screen)
            }
            while let (element, enclosing, listChild, location, parentType, parentBounds) = pending.popLast() {
                let type = element.elementType
                let id = element.identifier
                let bounds = pixels(element.frame)
                if (type == .slider && id == "generatorLengthSlider") || (type == .stepper && id == "generatorLengthStepper") {
                    locations[id, default: []].append(location)
                    continue
                }
                if Self.markerIDs.contains(id) { locations[id, default: []].append(location) }
                let overlaps = Self.overlapsInk(bounds, stepper: stepper.ink, slider: slider.ink)
                let children = element.children
                if !children.isEmpty {
                    let isControl = [.button, .slider, .stepper, .staticText, .textView, .image].contains(type)
                    if isControl && overlaps { failures.insert(.branchObstruction) }
                    let list = type == .collectionView || type == .table
                    let childEnclosing = list || type == .cell ? bounds : enclosing
                    let cellDepth = type == .cell ? location.path.count : location.cellDepth
                    let listDepth = list ? location.path.count : location.listDepth
                    pending.append(contentsOf: children.enumerated().map { index, node in
                        let child = AXLocation(path: location.path + [index], cellDepth: cellDepth, listDepth: listDepth)
                        return (node, childEnclosing, list, child, type, bounds)
                    })
                    continue
                }
                guard !bounds.isEmpty, overlaps, !Self.markerIDs.contains(id) else { continue }
                let failure: CaptureFailure?
                if type == .staticText, element.label == stepperLabel {
                    if stepper.host.contains(bounds) {
                        allowedLabels -= 1
                        failure = allowedLabels < 0 ? .duplicateLabelObstruction : nil
                    } else {
                        failure = .labelFrameObstruction
                    }
                } else {
                    let isOther = type == .other
                    let anonymous = isOther && id.isEmpty && element.label.isEmpty && element.title.isEmpty
                        && element.value == nil && element.placeholderValue == nil && !element.isSelected
                    if Self.provenBackdrop(
                        bounds, listChild: listChild, anonymous: anonymous, stepperHost: stepper.host,
                        sliderHost: slider.host, parent: parentBounds.intersection(screen),
                        listProof: slider.nativeList == stepper.nativeList ? slider.nativeList : nil
                    ), backdrop == nil {
                        backdrop = bounds
                        backdropPath = Array(location.path.dropLast())
                        failure = nil
                    } else {
                        failure = Self.leafFailure(
                            bounds, enclosing: enclosing, listChild: listChild, isOther: isOther, anonymous: anonymous
                        ) ?? (listChild ? .leafFrameObstruction : nil)
                    }
                }
                guard let failure else { continue }
                failures.insert(failure)
                if rejected.count == RejectedLeaf.limit {
                    leafOverflow = true
                    continue
                }
                rejected.append(RejectedLeaf(
                    bounds: bounds, failure: failure, location: location, parentType: parentType,
                    parentBounds: parentBounds, enclosing: enclosing
                ))
            }
            func uniqueLocation(_ id: String) -> AXLocation? {
                guard let matches = locations[id], matches.count == 1 else { return nil }
                return matches.first
            }
            if let backdropPath {
                let required = controls.map(\.1) + Self.markerIDs.sorted()
                for id in required {
                    guard let location = uniqueLocation(id), location.listDepth == backdropPath.count,
                          location.path.starts(with: backdropPath)
                    else {
                        failures.insert(.leafFrameObstruction)
                        continue
                    }
                }
            }
            for (index, leaf) in rejected.enumerated() {
                for (key, control) in controls {
                    let code = leaf.code(control: uniqueLocation(control), marker: uniqueLocation("generatorReviewProof-\(key)"))
                    leaves.append(LeafDiagnostic(slot: index + 1, key: key, bounds: leaf.bounds, code: code))
                }
            }
            return failures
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
        let row = CGRect(x: 0, y: 100, width: 200, height: 60)
        let ink = CGRect(x: 20, y: 120, width: 160, height: 20)
        let padding = CGRect(x: 20, y: 145, width: 160, height: 10)
        let leafFailure = GeneratorSnapshot.leafFailure
        XCTAssertNil(leafFailure(row, row, false, true, true))
        XCTAssertNil(leafFailure(row.insetBy(dx: -10, dy: 0), row, true, true, true))
        XCTAssertEqual(leafFailure(row, row, false, false, false), .leafObstruction)
        XCTAssertEqual(leafFailure(row, row, false, true, false), .leafIdentityObstruction)
        XCTAssertEqual(leafFailure(padding, row, false, true, true), .leafFrameObstruction)
        XCTAssertEqual(RejectedLeaf.relation(padding, to: padding), "equal")
        XCTAssertEqual(RejectedLeaf.relation(padding, to: ink), "below")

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

        let leaf = AXLocation(path: [0, 0, 1, 0, 0], cellDepth: 3, listDepth: 2)
        let marker = AXLocation(path: [0, 0, 1, 0, 1], cellDepth: 3, listDepth: 2)
        let stepper = AXLocation(path: [0, 0, 1, 1], cellDepth: 3, listDepth: 2)
        let sliderLocation = AXLocation(path: [0, 0, 2, 0], cellDepth: 3, listDepth: 2)
        XCTAssertEqual(leaf.relation(to: marker), "sibling")
        XCTAssertEqual(leaf.relation(to: stepper), "cell")
        XCTAssertEqual(leaf.relation(to: sliderLocation), "list")
    }

    @MainActor
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() throws {
        let reviewBinding = ProcessInfo.processInfo.environment["RC_GENERATOR_REVIEW"]
        let directory = reviewBinding.flatMap { Self.reviewDirectory(binding: $0) }
        defer {
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
        if reviewBinding != nil { verifyReviewObstructions() }
        if let directory, let reviewBinding {
            do {
                try verifyReviewTransport(in: directory, binding: reviewBinding)
            } catch {
                XCTFail("Generator proof transport regression could not be staged")
            }
        }
        try launchGenerator("length controls", reviewBinding: reviewBinding)
        let controls = try lengthControls()
        recordPhase("length minimum")
        let minimum = try setLength(8, from: controls)
        let short = minimum.offsets
        recordPhase("length capture-8")
        attachLocalScreenshot("generator-length-8")
        let low = isolatedReview(length: 8, layout: minimum, directory: directory)

        recordPhase("length maximum")
        var layout = try setLength(128, from: minimum)
        let long = layout.offsets
        recordPhase("length capture-128")
        attachLocalScreenshot("generator-length-max")
        let high = isolatedReview(length: 128, layout: layout, directory: directory)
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
