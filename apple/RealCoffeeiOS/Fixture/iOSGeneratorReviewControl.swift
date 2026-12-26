#if DEBUG && targetEnvironment(simulator)
import Compression
import CryptoKit
import SwiftUI
import UIKit
import notify

enum iOSGeneratorReviewFixture {
    @MainActor static let backdropColor = UIColor.white

    static var binding: String? {
        guard iOSUITestFixture.isActive, !iOSUITestFixture.isLong,
              let binding = ProcessInfo.processInfo.environment["RC_GENERATOR_REVIEW"], binding.utf8.count == 64,
              binding.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return binding
    }

    static func directory(binding: String) -> URL? {
        guard let root = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"],
              root.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent("realcoffee-generator-review-\(binding)", isDirectory: true)
    }
}

struct iOSGeneratorReviewControl<Content: View>: UIViewControllerRepresentable {
    enum Kind: String {
        case slider
        case stepper
    }

    let content: Content
    let kind: Kind
    let binding: String
    let length: Binding<Int>
    let stepperRange: ClosedRange<Int>

    func makeUIViewController(context: Context) -> Controller {
        Controller(content: content, kind: kind, binding: binding, length: length, stepperRange: stepperRange)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.host.rootView = content
        controller.length = length
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController controller: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let fit = controller.host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: fit.height)
    }

    final class Controller: UIViewController {
        let host: UIHostingController<Content>
        var length: Binding<Int>
        private let wrapper = GeneratorReviewBackdrop()
        private let kind: Kind
        private let binding: String
        private let stepperRange: ClosedRange<Int>
        private var token: Int32 = 0
        private var handled = Set<UInt64>()

        init(content: Content, kind: Kind, binding: String, length: Binding<Int>, stepperRange: ClosedRange<Int>) {
            host = UIHostingController(rootView: content)
            self.kind = kind
            self.binding = binding
            self.length = length
            self.stepperRange = stepperRange
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { return nil }

        deinit {
            if token != 0 { _ = notify_cancel(token) }
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            host.safeAreaRegions = []
            guard let surface = host.view else { return }
            addChild(host)
            wrapper.backgroundColor = iOSGeneratorReviewFixture.backdropColor
            wrapper.isOpaque = true
            wrapper.clipsToBounds = false
            wrapper.autoresizesSubviews = kind != .slider
            wrapper.frame = view.bounds
            view.addSubview(wrapper)
            surface.backgroundColor = .clear
            surface.isOpaque = false
            surface.clipsToBounds = false
            surface.frame = wrapper.bounds
            wrapper.addSubview(surface)
            host.didMove(toParent: self)
            for corner in [false, true] {
                let anchor = Anchor(kind: kind, corner: corner)
                anchor.surface = surface
                anchor.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(anchor)
                let horizontal = corner ? anchor.trailingAnchor.constraint(equalTo: view.trailingAnchor)
                    : anchor.leadingAnchor.constraint(equalTo: view.leadingAnchor)
                let vertical = corner ? anchor.bottomAnchor.constraint(equalTo: view.bottomAnchor)
                    : anchor.topAnchor.constraint(equalTo: view.topAnchor)
                NSLayoutConstraint.activate([
                    horizontal, vertical, anchor.widthAnchor.constraint(equalToConstant: 1),
                    anchor.heightAnchor.constraint(equalToConstant: 1),
                ])
            }
            let name = "io.damao.realcoffee.generator-review.\(binding)"
            _ = notify_register_dispatch(name, &token, .main) { [weak self] token in
                _ = MainActor.assumeIsolated { self?.capture(token) }
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if kind == .slider { view.setNeedsLayout() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            guard wrapper.superview === view else { return }
            wrapper.layoutSurface(host.view, sliderIn: kind == .slider ? view.window : nil)
        }

        private func capture(_ token: Int32) {
            var request: UInt64 = 0
            guard notify_get_state(token, &request) == NOTIFY_STATUS_OK, request > 255 else { return }
            let endpoint = request & 255
            guard endpoint == 8 || endpoint == 128, handled.insert(endpoint).inserted,
                  let directory = iOSGeneratorReviewFixture.directory(binding: binding) else { return }
            let data: Data
            do {
                data = try captureRecord(request, endpoint: Int(endpoint))
            } catch let location as GeneratorReviewPlane.GapLocation {
                data = Data(location.rawValue.utf8)
            } catch let failure as GeneratorReviewPlane.Failure {
                data = Data(failure.rawValue.utf8)
            } catch {
                data = Data(GeneratorReviewPlane.Failure.encode.rawValue.utf8)
            }
            var current: UInt64 = 0
            let destination = directory.appendingPathComponent("\(request)-\(kind.rawValue)")
            guard notify_get_state(token, &current) == NOTIFY_STATUS_OK, current == request,
                  !FileManager.default.fileExists(atPath: destination.path) else { return }
            try? data.write(to: destination, options: .atomic)
        }

        private func captureRecord(_ request: UInt64, endpoint: Int) throws -> Data {
            guard endpoint == length.wrappedValue, stepperRange == 8...128,
                  let surface = host.view, let window = surface.window,
                  let frame = GeneratorReviewPlane.rowFrame(on: surface, in: window, includeSideInsets: kind == .slider)
            else { throw GeneratorReviewPlane.Failure.preflight }
            let result = try GeneratorReviewPlane.capture(surface, wrapper: wrapper, slider: kind == .slider,
                                                           frame: frame, in: window)
            guard endpoint == length.wrappedValue, host.view === surface, surface.window === window,
                  GeneratorReviewPlane.rowFrame(on: surface, in: window, includeSideInsets: kind == .slider) == frame
            else { throw GeneratorReviewPlane.Failure.restored }
            let coordinates = result.frame.map(String.init).joined(separator: ":")
            let prefix = "isolated-plane-v1:\(binding):\(endpoint):\(kind.rawValue):\(coordinates):"
            let proof = prefix + hexDigest(Data(prefix.utf8) + result.raster)
            let ink = result.ink.map(String.init).joined(separator: ":")
            let list = result.list.map(String.init).joined(separator: ":")
            let witness = hexDigest(Data("\(request):\(proof):\(ink):\(list)".utf8))
            let record = Record(raster: result.raster, proof: proof, frame: result.frame, ink: result.ink,
                                list: result.list, witness: witness)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            return try encoder.encode(record)
        }

        private func hexDigest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        private struct Record: Encodable {
            let raster: Data
            let proof: String
            let frame: [Int]
            let ink: [Int]
            let list: [Int]
            let witness: String
        }
    }

    final class Anchor: UIView {
        weak var surface: UIView?
        let kind: Kind
        let corner: Bool

        init(kind: Kind, corner: Bool) {
            self.kind = kind
            self.corner = corner
            super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            let marker = corner ? "generatorReviewCorner" : "generatorReviewProof"
            accessibilityIdentifier = "\(marker)-\(kind.rawValue)"
            accessibilityLabel = "Generator control boundary"
        }

        required init?(coder: NSCoder) { return nil }

        override var accessibilityFrame: CGRect {
            get {
                guard let surface, let window = surface.window,
                      let frame = GeneratorReviewPlane.rowFrame(on: surface, in: window, includeSideInsets: kind == .slider)
                else { return .zero }
                let x = corner ? frame.maxX - 3 : frame.minX
                let y = corner ? frame.maxY - 3 : frame.minY
                let marker = CGRect(x: x / 3, y: y / 3, width: 1, height: 1)
                return UIAccessibility.convertToScreenCoordinates(marker, in: window)
            }
            set { super.accessibilityFrame = newValue }
        }
    }
}

private final class GeneratorReviewBackdrop: UIView {
    func layoutSurface(_ surface: UIView, sliderIn root: UIView?) {
        guard let owner = superview, surface.superview === self else { return }
        guard let root, let row = GeneratorReviewPlane.sliderBacking(on: owner, in: root) else {
            frame = owner.bounds
            surface.frame = bounds
            return
        }
        frame = row
        surface.frame = convert(owner.bounds, from: owner)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

@MainActor
private enum GeneratorReviewPlane {
    private static let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
    private static let scale = CGAffineTransform(scaleX: 3, y: 3)
    private static let band = 9
    private static let captureBounds = CGRect(x: 30, y: 780, width: 1146, height: 1587)

    struct Capture {
        let raster: Data
        let frame: [Int]
        let ink: [Int]
        let list: [Int]
    }

    enum Failure: String, Error {
        case preflight, hit, synthetic, isolate, traits, encode
        case original, restored, empty, overflow, ink, omission, blanks
        case liveMark = "live-mark"
        case liveGap = "live-gap"
    }

    enum GapLocation: String, Error {
        case rowTop = "live-gap-row-top"
        case rowBottom = "live-gap-row-bottom"
        case hostInterior = "live-gap-host-interior"
        case hostEdge = "live-gap-host-edge"
        case outsideHost = "live-gap-outside-host"
        case mixed = "live-gap-mixed"

        static func at(_ pixel: CGPoint, host: CGRect, row: CGRect) -> Self {
            let edge: CGFloat = 3
            if pixel.y - row.minY < edge { return .rowTop }
            if row.maxY - pixel.y < edge { return .rowBottom }
            if host.insetBy(dx: edge, dy: edge).contains(pixel) { return .hostInterior }
            if host.insetBy(dx: -edge, dy: -edge).contains(pixel) { return .hostEdge }
            return .outsideHost
        }
    }

    static func rowFrame(on surface: UIView, in coordinateView: UIView, includeSideInsets: Bool) -> CGRect? {
        let bounds = surface.convert(surface.bounds, to: coordinateView)
        let safeInterior = safePixels(in: coordinateView).insetBy(dx: CGFloat(band), dy: CGFloat(band))
        var visible = captureBounds.intersection(safeInterior)
        var row: CGRect?
        var ancestor: UIView? = surface
        while let view = ancestor {
            if row == nil {
                let content = (view as? UICollectionViewCell)?.contentView ?? (view as? UITableViewCell)?.contentView
                if let content {
                    guard surface.isDescendant(of: content) else { return nil }
                    row = content.convert(content.bounds, to: coordinateView)
                }
            }
            if includeSideInsets && (view.clipsToBounds || view.layer.masksToBounds) {
                let clip = view.convert(view.bounds, to: coordinateView).applying(scale)
                visible = visible.intersection(clip)
            }
            if view === coordinateView, let row {
                return wholeRowPixels(row, bounds: bounds, sliderInterior: includeSideInsets ? visible : nil)
            }
            ancestor = view.superview
        }
        return nil
    }

    private static func safePixels(in view: UIView) -> CGRect {
        view.bounds.inset(by: view.safeAreaInsets).applying(scale)
    }

    private static func wholeRowPixels(_ row: CGRect, bounds: CGRect, sliderInterior: CGRect?) -> CGRect? {
        guard row.contains(bounds), !bounds.isEmpty else { return nil }
        let pixels = row.applying(scale)
        let interior = pixels.intersection(sliderInterior ?? pixels)
        guard !interior.isEmpty else { return nil }
        let top = ceil(interior.minY)
        let bottom = floor(interior.maxY)
        let rowLeft = ceil(interior.minX)
        let rowRight = floor(interior.maxX)
        let control = bounds.applying(scale).integral
        if let sliderInterior, !sliderInterior.contains(bounds.applying(scale)) { return nil }
        guard top < bottom, rowLeft <= control.minX, control.maxX <= rowRight else { return nil }
        let left = sliderInterior == nil ? control.minX : rowLeft
        let right = sliderInterior == nil ? control.maxX : rowRight
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    static func sliderBacking(on owner: UIView, in root: UIView) -> CGRect? {
        guard let row = rowFrame(on: owner, in: root, includeSideInsets: true), row.height <= 204 else { return nil }
        return owner.convert(row.applying(scale.inverted()), from: root)
    }

    static func capture(
        _ surface: UIView, wrapper: GeneratorReviewBackdrop, slider: Bool, frame: CGRect, in window: UIWindow
    ) throws -> Capture {
        guard let scene = window.windowScene, scene.activationState == .foregroundActive,
              window.isKeyWindow, scene.windows.filter({ !$0.isHidden && $0.alpha > 0 }) == [window],
              scene.screen.scale == 3, scene.screen.bounds == screen, window.bounds == screen,
              window.convert(window.bounds, to: scene.screen.coordinateSpace) == screen,
              let parent = wrapper.superview, parent.subviews.first === wrapper,
              let output = generatedOutput(in: window), ownsContent(wrapper, surface: surface),
              let background = wrapper.backgroundColor?.resolvedColor(with: wrapper.traitCollection),
              background == iOSGeneratorReviewFixture.backdropColor,
              wrapper.isOpaque, background.cgColor.alpha == 1 else { throw Failure.preflight }
        guard let list = visibleList(surface, region: frame, in: window) else { throw Failure.original }
        let padded = frame.insetBy(dx: -CGFloat(band), dy: -CGFloat(band))
        let position = surface.convert(surface.bounds, to: window)
        let wrapperPosition = wrapper.convert(wrapper.bounds, to: window)
        let middle = CGPoint(x: position.midX, y: position.midY)
        guard captureBounds.contains(frame), !frame.isEmpty, frame.height <= 204,
              safePixels(in: window).contains(padded) else { throw Failure.preflight }
        guard let hit = window.hitTest(middle, with: nil),
              hit === surface || hit.isDescendant(of: surface) || hit === parent else { throw Failure.hit }
        guard syntheticCasesPass else { throw Failure.synthetic }

        let views = [wrapper, surface]
        let frames = views.map(\.frame)
        let traits = views.map(\.traitCollection)
        let tints = views.map(\.tintColor)
        let tintModes = views.map(\.tintAdjustmentMode)
        func verifySource() throws {
            guard wrapper.window === window, wrapper.superview === parent, parent.subviews.first === wrapper,
                  ownsContent(wrapper, surface: surface), wrapper.bounds.origin == .zero, views.map(\.frame) == frames,
                  wrapper.convert(wrapper.bounds, to: window) == wrapperPosition,
                  surface.convert(surface.bounds, to: window) == position,
                  views.allSatisfy({ !$0.isHidden && !$0.layer.isHidden }),
                  wrapper.isOpaque, wrapper.layer.opacity == 1, wrapper.layer.backgroundColor == background.cgColor,
                  window.layer.borderWidth == 0, visibleList(surface, region: frame, in: window) == list
            else { throw Failure.isolate }
            if slider {
                guard sliderBacking(on: parent, in: window) == wrapper.frame,
                      parent.convert(parent.bounds, to: window) == position else { throw Failure.isolate }
            }
            guard views.map(\.traitCollection) == traits, views.map(\.tintColor) == tints,
                  views.map(\.tintAdjustmentMode) == tintModes else { throw Failure.traits }
        }
        try verifySource()
        guard let reference = pixels(window, in: padded) else { throw Failure.original }
        try verifySource()
        let isolated = Result {
            try isolatedPixels(wrapper, surface: surface, excluding: output, in: window, margin: band) {
                pixels(window, in: padded)
            }
        }
        try verifySource()
        guard let restored = pixels(window, in: padded) else { throw Failure.restored }
        try verifySource()
        let host = position.applying(scale).offsetBy(dx: -padded.minX, dy: -padded.minY)
        let (raster, ink) = try reference.validatedCapture(isolated, restored: restored, margin: band, host: host)
        guard let compressed = compress(raster) else { throw Failure.encode }
        let nativeInk = ink.offsetBy(dx: padded.minX, dy: padded.minY)
        return Capture(raster: compressed, frame: coordinates(frame), ink: coordinates(nativeInk), list: coordinates(list))
    }

    private static func generatedOutput(in window: UIWindow) -> UITextView? {
        var views = window.subviews
        var output: UITextView?
        while let view = views.popLast() {
            views.append(contentsOf: view.subviews)
            if let text = view as? UITextView, text.accessibilityIdentifier == "generatorOutput" {
                guard output == nil else { return nil }
                output = text
            }
        }
        return output
    }

    private static func visibleList(_ surface: UIView, region: CGRect, in window: UIWindow) -> CGRect? {
        var ancestor: UIView? = surface
        var list: CGRect?
        while let view = ancestor {
            let bounds = view.convert(view.bounds, to: window).applying(scale)
            guard !view.isHidden, view.alpha == 1, view.transform.isIdentity,
                  CATransform3DIsIdentity(view.layer.transform), CATransform3DIsIdentity(view.layer.sublayerTransform),
                  view.layer.mask == nil, view.layer.animationKeys()?.isEmpty != false,
                  !(view.clipsToBounds || view.layer.masksToBounds) || bounds.contains(region) else { return nil }
            if list == nil && (view is UICollectionView || view is UITableView) {
                list = bounds.intersection(window.bounds.applying(scale)).integral
            }
            if view === window { return list }
            ancestor = view.superview
        }
        return nil
    }

    private static func ownsContent(_ wrapper: UIView, surface: UIView) -> Bool {
        wrapper.subviews == [surface] && wrapper.layer.sublayers == [surface.layer]
    }

    private static func withoutAnimations(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private static func isolatedPixels(
        _ wrapper: UIView, surface: UIView, excluding output: UIView, in root: UIView, margin: Int, draw: () -> Raster?
    ) throws -> (Data, CGRect) {
        guard ownsContent(wrapper, surface: surface), !surface.layer.isHidden else { throw Failure.isolate }
        var path = [(parent: CALayer, child: CALayer, layers: [CALayer])]()
        var siblings = [(layer: CALayer, hidden: Bool)]()
        var child = wrapper.layer
        while child !== root.layer {
            guard let parent = child.superlayer, let layers = parent.sublayers else { throw Failure.isolate }
            path.append((parent, child, layers))
            for layer in layers where layer !== child {
                siblings.append((layer, layer.isHidden))
            }
            child = parent
        }
        func excludesOutput() -> Bool {
            var ancestor: CALayer? = output.layer
            while let layer = ancestor {
                if siblings.contains(where: { $0.layer === layer && !$0.hidden }) { return layer.isHidden }
                ancestor = layer.superlayer
            }
            return false
        }
        let backings = [wrapper.layer] + path.map { $0.parent }
        let backgrounds = backings.map { ($0, $0.backgroundColor) }
        let position = surface.convert(surface.bounds, to: root)
        let wrapperPosition = wrapper.convert(wrapper.bounds, to: root)
        let traits = surface.traitCollection
        let tint = surface.tintColor
        withoutAnimations {
            for (layer, hidden) in siblings where !hidden { layer.isHidden = true }
        }
        defer {
            withoutAnimations {
                surface.layer.isHidden = false
                for (layer, color) in backgrounds { layer.backgroundColor = color }
                for (layer, hidden) in siblings where layer.isHidden != hidden { layer.isHidden = hidden }
            }
        }
        func verify(_ color: CGColor, hidden: Bool) throws {
            for (parent, child, layers) in path {
                guard parent.sublayers == layers, layers.filter({ !$0.isHidden }) == [child] else { throw Failure.isolate }
            }
            guard excludesOutput(), ownsContent(wrapper, surface: surface),
                  backings.allSatisfy({ $0.backgroundColor == color }),
                  surface.layer.isHidden == hidden, !root.layer.isHidden,
                  wrapper.convert(wrapper.bounds, to: root) == wrapperPosition,
                  surface.convert(surface.bounds, to: root) == position else { throw Failure.isolate }
            guard surface.traitCollection == traits, surface.tintColor == tint else { throw Failure.traits }
        }
        func render(_ color: UIColor, hidden: Bool) throws -> Raster {
            withoutAnimations {
                for layer in backings { layer.backgroundColor = color.cgColor }
                surface.layer.isHidden = hidden
            }
            try verify(color.cgColor, hidden: hidden)
            guard let raster = draw() else { throw Failure.isolate }
            try verify(color.cgColor, hidden: hidden)
            return raster
        }
        let white = iOSGeneratorReviewFixture.backdropColor
        let first = try render(white, hidden: false)
        let omitted = try render(white, hidden: true)
        let dark = try render(.black, hidden: true)
        let light = try render(white, hidden: true)
        let last = try render(white, hidden: false)
        guard omitted.data == light.data else { throw Failure.blanks }
        return try last.verified(margin: margin, reference: first, withoutControl: omitted, light: light, dark: dark)
    }

    private static func pixels(_ window: UIWindow, in frame: CGRect) -> Raster? {
        pixels(in: frame) { _ in
            window.drawHierarchy(in: window.bounds.offsetBy(dx: -frame.minX / 3, dy: -frame.minY / 3),
                                 afterScreenUpdates: true)
        }
    }

    private static func pixels(in frame: CGRect, draw: (CGContext) -> Bool) -> Raster? {
        let width = Int(frame.width)
        let height = Int(frame.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: ceil(frame.width / 3), height: ceil(frame.height / 3))
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        var complete = false
        let image = renderer.image { rendererContext in
            complete = draw(rendererContext.cgContext)
        }
        let crop = CGRect(x: 0, y: 0, width: width, height: height)
        guard complete, let cgImage = image.cgImage?.cropping(to: crop), cgImage.width == width, cgImage.height == height,
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 4 * width, space: color,
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = bitmap.data else { return nil }
        bitmap.draw(cgImage, in: crop)
        let data = Data(bytes: bytes, count: 4 * width * height)
        return Raster(data: data, width: width, height: height)
    }

    private static func coordinates(_ rect: CGRect) -> [Int] {
        [rect.minX, rect.minY, rect.maxX, rect.maxY].map { Int($0) }
    }

    private static func compress(_ raster: Data) -> Data? {
        var compressed = Data(count: 45_000)
        let count = compressed.withUnsafeMutableBytes { buffer in
            raster.withUnsafeBytes { source in
                guard let to = buffer.bindMemory(to: UInt8.self).baseAddress,
                      let from = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(to, buffer.count, from, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        return count > 0 ? compressed.prefix(count) : nil
    }

    private static func syntheticRowBackingPasses() -> Bool {
        let row = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 9))
        let backdrop = GeneratorReviewBackdrop(frame: CGRect(x: 4, y: 1, width: 4, height: 6))
        let surface = UIView(frame: backdrop.bounds)
        let unrelated = UIView(frame: CGRect(x: 10, y: 1, width: 1, height: 1))
        row.backgroundColor = iOSGeneratorReviewFixture.backdropColor
        backdrop.backgroundColor = iOSGeneratorReviewFixture.backdropColor
        backdrop.isOpaque = true
        surface.backgroundColor = .clear
        surface.isOpaque = false
        unrelated.backgroundColor = .magenta
        row.addSubview(backdrop)
        row.addSubview(unrelated)
        backdrop.addSubview(surface)
        for x in [-2, 1] {
            let mark = UIView(frame: CGRect(x: x, y: 3, width: 1, height: 1))
            mark.backgroundColor = .black
            surface.addSubview(mark)
        }
        let probe = CGRect(x: 0, y: 0, width: 36, height: 27)
        func draw() -> Raster? {
            pixels(in: probe) { context in
                row.layer.render(in: context)
                return true
            }
        }
        func capture(host: CGRect? = nil) throws -> CGRect {
            guard let original = draw() else { throw Failure.original }
            let isolated = Result {
                try isolatedPixels(backdrop, surface: surface, excluding: unrelated, in: row, margin: 1, draw: draw)
            }
            guard let restored = draw() else { throw Failure.restored }
            return try original.validatedCapture(isolated, restored: restored, margin: 1, host: host).1
        }
        guard (try? capture()) == CGRect(x: 6, y: 12, width: 12, height: 3) else { return false }
        row.backgroundColor = .red
        do {
            _ = try capture()
            return false
        } catch {
            guard (error as? Failure) == .liveGap else { return false }
        }

        let root = UIView(frame: screen)
        let cell = UICollectionViewCell(frame: CGRect(x: 32, y: 300, width: 12, height: 9))
        root.addSubview(cell)
        cell.contentView.frame = cell.bounds
        cell.contentView.addSubview(row)
        let owner = UIView(frame: backdrop.frame)
        row.insertSubview(owner, belowSubview: unrelated)
        owner.addSubview(backdrop)
        backdrop.frame = owner.bounds
        let host = surface.convert(surface.bounds, to: row).applying(scale)
        let overhang = UIView(frame: CGRect(x: 6, y: 3, width: 1, height: 1))
        overhang.backgroundColor = .black
        surface.addSubview(overhang)
        backdrop.layoutSurface(surface, sliderIn: root)
        guard backdrop.convert(backdrop.bounds, to: row) == row.bounds,
              surface.convert(surface.bounds, to: row).applying(scale) == host,
              (try? capture(host: host)) == CGRect(x: 6, y: 12, width: 27, height: 3) else { return false }
        unrelated.frame = CGRect(x: 9, y: 4, width: 1, height: 1)
        do {
            _ = try capture(host: host)
            return false
        } catch {
            guard (error as? GapLocation) == .outsideHost else { return false }
        }
        root.addSubview(row)
        backdrop.layoutSurface(surface, sliderIn: root)
        return backdrop.frame == owner.bounds && surface.convert(surface.bounds, to: row).applying(scale) == host
    }

    private static func syntheticGapLocationsPass() -> Bool {
        let width = 24
        let height = 18
        let host = CGRect(x: 8, y: 5, width: 8, height: 8)
        let marks = [CGPoint(x: 2, y: 1), CGPoint(x: 21, y: 16)]
        func raster(_ marks: [CGPoint]) -> Raster {
            var bytes = Data(repeating: 255, count: 4 * width * height)
            for point in marks {
                let start = 4 * (Int(point.y) * width + Int(point.x))
                bytes.replaceSubrange(start..<start + 4, with: [0, 0, 0, 255])
            }
            return Raster(data: bytes, width: width, height: height)
        }
        let isolated = raster(marks)
        let ink = CGRect(x: 2, y: 1, width: 20, height: 16)
        let sample = isolated.cropped(margin: 1)
        let verified = Result<(Data, CGRect), any Error>.success((sample, ink))
        func failure(_ original: Raster, restored: Raster) -> (any Error)? {
            do {
                _ = try original.validatedCapture(verified, restored: restored, margin: 1, host: host)
                return nil
            } catch {
                return error
            }
        }
        let cases: [([CGPoint], GapLocation)] = [
            ([CGPoint(x: 3, y: 2)], .rowTop),
            ([CGPoint(x: 3, y: 15)], .rowBottom),
            ([CGPoint(x: 11, y: 8)], .hostInterior),
            ([CGPoint(x: 7, y: 8)], .hostEdge),
            ([CGPoint(x: 8, y: 8)], .hostEdge),
            ([CGPoint(x: 4, y: 8)], .outsideHost),
            ([CGPoint(x: 3, y: 2), CGPoint(x: 11, y: 8)], .mixed),
        ]
        for (points, location) in cases {
            let original = raster(marks + points)
            guard (failure(original, restored: original) as? GapLocation) == location else { return false }
        }
        let gapAndMark = raster([marks[0], CGPoint(x: 3, y: 2)])
        return failure(isolated, restored: isolated) == nil
            && (failure(gapAndMark, restored: gapAndMark) as? Failure) == .liveMark
            && (failure(gapAndMark, restored: isolated) as? Failure) == .restored
    }

    private static let syntheticCasesPass: Bool = {
        guard syntheticRowBackingPasses(), syntheticGapLocationsPass() else { return false }
        let parent = UIView(frame: CGRect(x: 0, y: 0, width: 80, height: 40))
        let backdrop = GeneratorReviewBackdrop(frame: parent.bounds)
        let surface = UIView(frame: backdrop.bounds)
        parent.addSubview(backdrop)
        backdrop.addSubview(surface)
        let middle = CGPoint(x: 40, y: 20)
        guard parent.hitTest(middle, with: nil) === surface else { return false }
        surface.isUserInteractionEnabled = false
        guard parent.hitTest(middle, with: nil) === parent else { return false }
        let obstruction = UIView(frame: parent.bounds)
        parent.addSubview(obstruction)
        guard parent.hitTest(middle, with: nil) === obstruction else { return false }
        let root = UIView(frame: screen)
        let clip = UIView(frame: CGRect(x: 4, y: 280, width: 380, height: 180))
        clip.clipsToBounds = true
        root.addSubview(clip)
        let cell = UICollectionViewCell(frame: CGRect(x: -4, y: 20, width: 402, height: 48))
        clip.addSubview(cell)
        let content = cell.contentView
        content.frame = cell.bounds
        let wrapper = UIView(frame: CGRect(x: 16, y: 8, width: 362, height: 32))
        let control = UIView(frame: wrapper.bounds)
        wrapper.addSubview(control)
        guard rowFrame(on: control, in: root, includeSideInsets: true) == nil else { return false }
        content.addSubview(wrapper)
        guard rowFrame(on: control, in: root, includeSideInsets: true) == CGRect(x: 30, y: 900, width: 1122, height: 144),
              rowFrame(on: control, in: root, includeSideInsets: false) == CGRect(x: 48, y: 900, width: 1086, height: 144),
              ownsContent(wrapper, surface: control) else { return false }
        clip.frame.size.width -= 8
        guard rowFrame(on: control, in: root, includeSideInsets: true) == nil else { return false }
        clip.frame.size.width += 8
        let insetFrame = wrapper.frame
        wrapper.frame.origin.y -= 9
        guard rowFrame(on: control, in: root, includeSideInsets: true) == nil else { return false }
        wrapper.frame = insetFrame
        cell.addSubview(wrapper)
        guard rowFrame(on: control, in: root, includeSideInsets: true) == nil else { return false }
        let foreignView = UIView()
        wrapper.addSubview(foreignView)
        guard !ownsContent(wrapper, surface: control) else { return false }
        foreignView.removeFromSuperview()
        wrapper.layer.addSublayer(CALayer())
        guard !ownsContent(wrapper, surface: control) else { return false }

        let topRow = CGRect(x: 20.5, y: 40.5, width: 200, height: 48)
        let bottomRow = topRow.offsetBy(dx: 0, dy: topRow.height)
        let stepper = wholeRowPixels(topRow, bounds: topRow.insetBy(dx: 16, dy: 8), sliderInterior: nil)
        let slider = wholeRowPixels(bottomRow, bounds: bottomRow.insetBy(dx: 16, dy: 8),
                                    sliderInterior: bottomRow.applying(scale))
        guard stepper == CGRect(x: 109, y: 122, width: 505, height: 143),
              slider == CGRect(x: 62, y: 266, width: 599, height: 143),
              wholeRowPixels(topRow, bounds: topRow, sliderInterior: nil) == nil else { return false }

        parent.backgroundColor = .red
        backdrop.backgroundColor = .blue
        backdrop.isOpaque = true
        backdrop.frame = CGRect(x: 10, y: 11, width: 1, height: 1)
        surface.frame = backdrop.bounds
        surface.backgroundColor = .black
        obstruction.backgroundColor = .magenta
        for layer in [CALayer(), CAShapeLayer(), CAReplicatorLayer()] {
            backdrop.layer.addSublayer(layer)
            guard !ownsContent(backdrop, surface: surface) else { return false }
            layer.removeFromSuperlayer()
            parent.layer.addSublayer(layer)
            layer.frame = parent.bounds
            layer.backgroundColor = UIColor.green.cgColor
        }
        let foreign = (parent.layer.sublayers ?? []).filter { $0 !== backdrop.layer }
        let hidden = CALayer()
        hidden.isHidden = true
        parent.layer.addSublayer(hidden)
        let originalColor = parent.layer.backgroundColor
        let backdropColor = backdrop.layer.backgroundColor
        @MainActor
        func restored() -> Bool {
            !surface.layer.isHidden && hidden.isHidden && foreign.allSatisfy({ !$0.isHidden })
                && ownsContent(backdrop, surface: surface) && parent.layer.backgroundColor == originalColor
                && backdrop.layer.backgroundColor == backdropColor
        }
        let probe = CGRect(x: 29, y: 32, width: 7, height: 5)
        let source = try? isolatedPixels(backdrop, surface: surface, excluding: obstruction, in: parent, margin: 0) {
            guard foreign.allSatisfy({ $0.isHidden }), hidden.isHidden,
                  ownsContent(backdrop, surface: surface),
                  parent.layer.backgroundColor == backdrop.layer.backgroundColor else { return nil }
            return pixels(in: probe) { context in
                context.translateBy(x: -probe.minX / 3, y: -probe.minY / 3)
                parent.layer.render(in: context)
                return true
            }
        }
        guard restored() else { return false }
        var drewUnsafeSource = false
        let unsafe = try? isolatedPixels(backdrop, surface: surface, excluding: surface, in: parent, margin: 0) {
            drewUnsafeSource = true
            return nil
        }
        guard unsafe == nil, !drewUnsafeSource, restored() else { return false }
        let extra = CALayer()
        let invalid = try? isolatedPixels(backdrop, surface: surface, excluding: obstruction, in: parent, margin: 0) {
            parent.layer.addSublayer(extra)
            return Raster(data: Data(repeating: 255, count: 140), width: 7, height: 5)
        }
        extra.removeFromSuperlayer()
        guard invalid == nil, restored() else { return false }
        let whiteLine = Data(repeating: 255, count: 28)
        let blackCenter = Data([0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255])
        let centerLine = whiteLine.prefix(4) + blackCenter + whiteLine.suffix(12)
        guard source?.0 == whiteLine + centerLine + centerLine + centerLine + whiteLine else { return false }
        let white = Data([255, 255, 255, 255])
        let black = Data([0, 0, 0, 255])
        let privatePixel = Data([9, 123, 55, 255])
        let blankRow = Data(repeating: 255, count: 28)
        func raster(_ row: Data, top: Data? = nil) -> Raster {
            Raster(data: (top ?? blankRow) + row + blankRow, width: 7, height: 3)
        }
        let host = white + black + white + black + white
        let controlRow = white + host + white
        let isolated = raster(controlRow)
        let empty = raster(blankRow)
        let overflow = raster(controlRow, top: controlRow)
        let edgeInk = raster(controlRow, top: white + black + Data(repeating: 255, count: 20))
        let unrelated = privatePixel + blankRow.dropFirst(4)
        let reference = raster(controlRow, top: unrelated)
        let omitted = raster(blankRow, top: unrelated)
        let changedPadding = raster(white + privatePixel + black + white + black + white + white, top: unrelated)
        let changedInterior = raster(white + white + black + privatePixel + black + white + white)
        let obstructedInk = raster(white + white + privatePixel + white + black + white + white)
        let sameColorOverlay = raster(white + white + black + white + white + white + white)
        let blackLine = Data(Array(repeating: [UInt8(0), 0, 0, 255], count: 7).joined())
        let dark = Raster(data: blackLine + blackLine + blackLine, width: 7, height: 3)
        let contaminated = raster(white + white + white + privatePixel + white + white + white)
        let covered = Raster(data: blackLine + blackLine.prefix(12) + privatePixel + blackLine.suffix(12) + blackLine,
                             width: 7, height: 3)
        @MainActor
        func rejected(_ failure: Failure, draw: () -> Raster?) -> Bool {
            do {
                _ = try isolatedPixels(backdrop, surface: surface, excluding: obstruction, in: parent, margin: 1, draw: draw)
                return false
            } catch {
                return (error as? Failure) == failure && restored()
            }
        }
        let backingFrame = backdrop.frame
        guard rejected(.isolate, draw: {
            backdrop.frame.size.width += 1
            return isolated
        }) else { return false }
        backdrop.frame = backingFrame
        var blanks = [isolated, empty, dark, contaminated, isolated].makeIterator()
        var controls = [isolated, empty, dark, empty, changedInterior].makeIterator()
        guard rejected(.blanks, draw: { blanks.next() }),
              rejected(.ink, draw: { controls.next() }) else { return false }
        var interrupted = false
        guard rejected(.isolate, draw: {
            if !surface.layer.isHidden { return isolated }
            if backdrop.layer.backgroundColor == UIColor.white.cgColor { return empty }
            interrupted = true
            return nil
        }), interrupted else { return false }
        guard rejected(.isolate, draw: {
            backdrop.layer.backgroundColor = UIColor.green.cgColor
            return isolated
        }), rejected(.isolate, draw: {
            hidden.isHidden = false
            return isolated
        }) else { return false }
        func proven(_ light: Raster, _ black: Raster) -> Data? {
            let result = try? isolated.verified(margin: 1, reference: isolated, withoutControl: light,
                                                light: light, dark: black)
            return result?.0
        }
        guard proven(empty, dark) == host,
              proven(contaminated, dark) == nil,
              proven(empty, covered) == nil,
              proven(empty, empty) == nil,
              proven(isolated, dark) == nil,
              proven(empty, raster(blackLine, top: blackLine)) == host else { return false }
        func failure(_ source: Raster, reference: Raster, omitted: Raster) -> Failure? {
            do {
                _ = try source.verified(margin: 1, reference: reference, withoutControl: omitted, light: empty, dark: dark)
                return nil
            } catch {
                return error as? Failure
            }
        }
        guard let (sample, ink) = try? isolated.verified(margin: 1, reference: reference, withoutControl: omitted,
                                                         light: empty, dark: dark),
              sample == host, ink == CGRect(x: 2, y: 1, width: 3, height: 1) else { return false }
        let matchingIsolates = Result {
            try isolated.verified(margin: 1, reference: isolated, withoutControl: empty, light: empty, dark: dark)
        }
        func captureFailure(_ original: Raster, restored: Raster) -> Failure? {
            do {
                _ = try original.validatedCapture(matchingIsolates, restored: restored, margin: 1)
                return nil
            } catch {
                return error as? Failure
            }
        }
        guard let live = try? reference.validatedCapture(matchingIsolates, restored: reference, margin: 1),
              live.0 == host, live.1 == ink,
              captureFailure(obstructedInk, restored: obstructedInk) == .liveMark,
              captureFailure(changedInterior, restored: changedInterior) == .liveGap,
              captureFailure(reference, restored: changedPadding) == .restored else { return false }
        return failure(empty, reference: reference, omitted: omitted) == .empty
            && failure(overflow, reference: reference, omitted: omitted) == .overflow
            && failure(edgeInk, reference: reference, omitted: omitted) == .overflow
            && failure(isolated, reference: changedPadding, omitted: omitted) == .ink
            && failure(isolated, reference: changedInterior, omitted: empty) == .ink
            && failure(isolated, reference: obstructedInk, omitted: empty) == .ink
            && failure(isolated, reference: reference, omitted: empty) == .overflow
            && failure(isolated, reference: isolated, omitted: sameColorOverlay) == .omission
            && failure(isolated, reference: reference, omitted: reference) == .omission
    }()

    private struct Raster {
        let data: Data
        let width: Int
        let height: Int

        func verified(
            margin: Int, reference: Raster, withoutControl: Raster, light: Raster, dark: Raster
        ) throws -> (Data, CGRect) {
            guard width > 2 * margin, height > 2 * margin, data.count == 4 * width * height,
                  [reference, withoutControl, light, dark].allSatisfy({
                      $0.width == width && $0.height == height && $0.data.count == data.count
                  }) else { throw Failure.isolate }
            let interior = CGRect(x: margin, y: margin, width: width - 2 * margin, height: height - 2 * margin)
            guard let ink = ink(comparedTo: light.data) else { throw Failure.empty }
            guard interior.contains(ink) else { throw Failure.overflow }
            guard self.cropped(margin: margin) == reference.cropped(margin: margin) else { throw Failure.ink }
            guard reference.sameMargin(as: withoutControl, margin: margin) else { throw Failure.overflow }
            let span = 4 * Int(ink.width)
            let white = Data(repeating: 255, count: span)
            let black = Data(Array(repeating: [UInt8(0), 0, 0, 255], count: Int(ink.width)).joined())
            var clean = Data(repeating: 255, count: data.count)
            for row in Int(ink.minY)..<Int(ink.maxY) {
                let start = 4 * (row * width + Int(ink.minX))
                let range = start..<start + span
                guard light.data[range] == white, dark.data[range] == black,
                      withoutControl.data[range] == white else { throw Failure.omission }
                clean.replaceSubrange(range, with: data[range])
            }
            let result = Raster(data: clean, width: width, height: height)
            return (result.cropped(margin: margin), ink)
        }

        func validatedCapture(
            _ isolated: Result<(Data, CGRect), any Error>, restored: Raster, margin: Int, host: CGRect? = nil
        ) throws -> (Data, CGRect) {
            guard restored.width == width, restored.height == height else { throw Failure.restored }
            let original = cropped(margin: margin)
            guard restored.cropped(margin: margin) == original else { throw Failure.restored }
            let (pixels, ink) = try isolated.get()
            let rowWidth = width - 2 * margin
            let interior = CGRect(x: margin, y: margin, width: rowWidth, height: height - 2 * margin)
            guard pixels.count == original.count, !ink.isEmpty, ink == ink.integral, interior.contains(ink)
            else { throw Failure.overflow }
            let left = Int(ink.minX) - margin
            let span = 4 * Int(ink.width)
            let white = Data(repeating: 255, count: 4)
            var changedGap = false
            var gapLocation: GapLocation?
            for row in Int(ink.minY)..<Int(ink.maxY) {
                let start = 4 * ((row - margin) * rowWidth + left)
                let range = start..<start + span
                if pixels[range] == original[range] { continue }
                changedGap = true
                for offset in stride(from: start, to: start + span, by: 4) {
                    let pixel = offset..<offset + 4
                    if pixels[pixel] == original[pixel] { continue }
                    guard pixels[pixel] == white else { throw Failure.liveMark }
                    guard let host, gapLocation != .mixed else { continue }
                    let column = (offset - start) / 4 + Int(ink.minX)
                    let point = CGPoint(x: CGFloat(column) + 0.5, y: CGFloat(row) + 0.5)
                    let location = GapLocation.at(point, host: host, row: interior)
                    if let previous = gapLocation, previous != location {
                        gapLocation = .mixed
                    } else {
                        gapLocation = location
                    }
                }
            }
            if let gapLocation { throw gapLocation }
            guard !changedGap else { throw Failure.liveGap }
            return (pixels, ink)
        }

        private func sameMargin(as other: Raster, margin: Int) -> Bool {
            let stride = 4 * width
            let edge = 4 * margin
            for row in 0..<height {
                let start = row * stride
                let end = start + stride
                if row < margin || row >= height - margin {
                    guard data[start..<end] == other.data[start..<end] else { return false }
                } else {
                    guard data[start..<start + edge] == other.data[start..<start + edge],
                          data[end - edge..<end] == other.data[end - edge..<end] else { return false }
                }
            }
            return true
        }

        private func ink(comparedTo background: Data) -> CGRect? {
            data.withUnsafeBytes { bytes in
                background.withUnsafeBytes { other in
                    var left = width
                    var right = 0
                    var top = height
                    var bottom = 0
                    for y in 0..<height {
                        for x in 0..<width {
                            let offset = 4 * (y * width + x)
                            let pixel = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                            let base = other.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                            if pixel == base { continue }
                            left = min(left, x)
                            right = max(right, x + 1)
                            top = min(top, y)
                            bottom = max(bottom, y + 1)
                        }
                    }
                    guard left < right, top < bottom else { return nil }
                    return CGRect(x: left, y: top, width: right - left, height: bottom - top)
                }
            }
        }

        func cropped(margin: Int) -> Data {
            var cropped = Data()
            for row in margin..<height - margin {
                let offset = 4 * row * width
                cropped.append(data[offset + 4 * margin..<offset + 4 * (width - margin)])
            }
            return cropped
        }
    }
}
#endif
