#if DEBUG && targetEnvironment(simulator)
import Compression
import CryptoKit
import SwiftUI
import UIKit
import notify

enum iOSGeneratorReviewFixture {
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
            wrapper.backgroundColor = .secondarySystemGroupedBackground
            wrapper.isOpaque = true
            wrapper.clipsToBounds = false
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

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            guard wrapper.superview === view else { return }
            wrapper.frame = view.bounds
            host.view.frame = wrapper.bounds
        }

        private func capture(_ token: Int32) {
            var request: UInt64 = 0
            guard notify_get_state(token, &request) == NOTIFY_STATUS_OK, request == 8 || request == 128,
                  handled.insert(request).inserted,
                  let directory = iOSGeneratorReviewFixture.directory(binding: binding) else { return }
            let data: Data
            do {
                data = try captureRecord(request)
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

        private func captureRecord(_ request: UInt64) throws -> Data {
            guard Int(request) == length.wrappedValue, stepperRange == 8...128,
                  let surface = host.view, let window = surface.window,
                  let frame = GeneratorReviewPlane.rowFrame(on: surface, in: window, includeSideInsets: kind == .slider)
            else { throw GeneratorReviewPlane.Failure.preflight }
            let result = try GeneratorReviewPlane.capture(surface, wrapper: wrapper, frame: frame, in: window)
            guard Int(request) == length.wrappedValue else { throw GeneratorReviewPlane.Failure.restored }
            let coordinates = result.frame.map(String.init).joined(separator: ":")
            let prefix = "isolated-plane-v1:\(binding):\(request):\(kind.rawValue):\(coordinates):"
            let proof = prefix + hexDigest(Data(prefix.utf8) + result.raster)
            let ink = result.ink.map(String.init).joined(separator: ":")
            let list = result.list.map(String.init).joined(separator: ":")
            let witness = hexDigest(Data("\(proof):\(ink):\(list)".utf8))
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
        case original, restored, empty, overflow, ink, omission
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
        let top = ceil(pixels.minY)
        let bottom = floor(pixels.maxY)
        let horizontal = pixels.intersection(sliderInterior ?? pixels)
        guard !horizontal.isEmpty else { return nil }
        let rowLeft = ceil(horizontal.minX)
        let rowRight = floor(horizontal.maxX)
        let control = bounds.applying(scale).integral
        guard top < bottom, rowLeft <= control.minX, control.maxX <= rowRight else { return nil }
        let left = sliderInterior == nil ? control.minX : rowLeft
        let right = sliderInterior == nil ? control.maxX : rowRight
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    static func capture(_ surface: UIView, wrapper: GeneratorReviewBackdrop, frame: CGRect, in window: UIWindow) throws -> Capture {
        let region = CGRect(x: frame.minX / 3, y: frame.minY / 3, width: frame.width / 3, height: frame.height / 3)
        guard let scene = window.windowScene, scene.activationState == .foregroundActive,
              window.isKeyWindow, scene.windows.filter({ !$0.isHidden && $0.alpha > 0 }) == [window],
              scene.screen.scale == 3, scene.screen.bounds == screen, window.bounds == screen,
              window.convert(window.bounds, to: scene.screen.coordinateSpace) == screen,
              let parent = wrapper.superview, parent.subviews.first === wrapper,
              ownsContent(wrapper, surface: surface),
              let background = wrapper.backgroundColor?.resolvedColor(with: wrapper.traitCollection),
              wrapper.isOpaque, background.cgColor.alpha == 1, let list = visibleList(surface, region: region, in: window)
        else { throw Failure.preflight }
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
                  window.layer.borderWidth == 0, visibleList(surface, region: region, in: window) == list
            else { throw Failure.isolate }
            guard views.map(\.traitCollection) == traits, views.map(\.tintColor) == tints,
                  views.map(\.tintAdjustmentMode) == tintModes else { throw Failure.traits }
        }
        try verifySource()
        guard let reference = pixels(window, in: padded) else { throw Failure.original }
        try verifySource()
        guard let withoutControl = omission(of: surface, in: window, padded: padded) else { throw Failure.omission }
        try verifySource()
        let isolated = isolatedPixels(wrapper, at: wrapperPosition, background: background, in: padded)
        try verifySource()
        guard let restored = pixels(window, in: padded),
              restored.cropped(margin: band) == reference.cropped(margin: band) else { throw Failure.restored }
        try verifySource()
        guard let isolated else { throw Failure.isolate }
        let (raster, ink) = try isolated.verified(margin: band, reference: reference, withoutControl: withoutControl)
        guard let compressed = compress(raster) else { throw Failure.encode }
        let nativeInk = ink.offsetBy(dx: padded.minX, dy: padded.minY)
        return Capture(raster: compressed, frame: coordinates(frame), ink: coordinates(nativeInk), list: coordinates(list))
    }

    private static func visibleList(_ surface: UIView, region: CGRect, in window: UIWindow) -> CGRect? {
        var ancestor: UIView? = surface
        var list: CGRect?
        while let view = ancestor {
            let rect = window.convert(region, to: view)
            guard !view.isHidden, view.alpha == 1, view.transform.isIdentity,
                  CATransform3DIsIdentity(view.layer.transform), CATransform3DIsIdentity(view.layer.sublayerTransform),
                  view.layer.mask == nil, view.layer.animationKeys()?.isEmpty != false,
                  !(view.clipsToBounds || view.layer.masksToBounds) || view.bounds.contains(rect) else { return nil }
            if list == nil && (view is UICollectionView || view is UITableView) {
                let bounds = view.convert(view.bounds, to: window).intersection(window.bounds)
                list = bounds.applying(scale).integral
            }
            if view === window { return list }
            ancestor = view.superview
        }
        return nil
    }

    private static func omission(of surface: UIView, in window: UIWindow, padded: CGRect) -> Raster? {
        surface.isHidden = true
        defer { surface.isHidden = false }
        let raster = pixels(window, in: padded)
        return surface.isHidden && surface.layer.isHidden ? raster : nil
    }

    private static func ownsContent(_ wrapper: UIView, surface: UIView) -> Bool {
        wrapper.subviews == [surface] && wrapper.layer.sublayers == [surface.layer]
    }

    private static func isolatedPixels(
        _ wrapper: GeneratorReviewBackdrop, at position: CGRect, background: UIColor, in frame: CGRect
    ) -> Raster? {
        pixels(in: frame) { context in
            context.setFillColor(background.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: ceil(frame.width / 3), height: ceil(frame.height / 3)))
            context.translateBy(x: position.minX - frame.minX / 3, y: position.minY - frame.minY / 3)
            wrapper.layer.render(in: context)
            return true
        }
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
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
              let bytes = bitmap.data else { return nil }
        bitmap.draw(cgImage, in: crop)
        var data = Data(bytes: bytes, count: 4 * width * height)
        for index in stride(from: 3, to: data.count, by: 4) { data[index] = 255 }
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

    private static let syntheticCasesPass: Bool = {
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
        backdrop.backgroundColor = .white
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
        let source = isolatedPixels(backdrop, at: backdrop.frame, background: .white,
                                    in: CGRect(x: 29, y: 32, width: 7, height: 5))
        let whiteLine = Data(repeating: 255, count: 28)
        let blackCenter = Data([0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255])
        let centerLine = whiteLine.prefix(4) + blackCenter + whiteLine.suffix(12)
        guard source?.data == whiteLine + centerLine + centerLine + centerLine + whiteLine else { return false }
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
        func failure(_ source: Raster, reference: Raster, omitted: Raster) -> Failure? {
            do {
                _ = try source.verified(margin: 1, reference: reference, withoutControl: omitted)
                return nil
            } catch {
                return error as? Failure
            }
        }
        guard let (pixels, ink) = try? isolated.verified(margin: 1, reference: reference, withoutControl: omitted),
              pixels == host, ink == CGRect(x: 2, y: 1, width: 3, height: 1) else { return false }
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

        func verified(margin: Int, reference: Raster, withoutControl: Raster) throws -> (Data, CGRect) {
            let inkLimit = CGRect(x: margin, y: margin, width: width - 2 * margin, height: height - 2 * margin)
            guard let ink = ink() else { throw Failure.empty }
            guard inkLimit.contains(ink) else { throw Failure.overflow }
            guard reference.width == width, reference.height == height else { throw Failure.original }
            guard withoutControl.width == width, withoutControl.height == height else { throw Failure.omission }
            let exported = cropped(margin: margin)
            guard exported == reference.cropped(margin: margin) else { throw Failure.ink }
            guard reference.sameMargin(as: withoutControl, margin: margin) else { throw Failure.overflow }
            let blank = data.prefix(4)
            for row in Int(ink.minY)..<Int(ink.maxY) {
                for column in Int(ink.minX)..<Int(ink.maxX) {
                    let offset = 4 * (row * width + column)
                    let range = offset..<offset + 4
                    let pixel = data[range]
                    if pixel != blank && pixel == withoutControl.data[range] { throw Failure.omission }
                }
            }
            return (exported, ink)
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

        private func ink() -> CGRect? {
            data.withUnsafeBytes { bytes in
                let blank = bytes.loadUnaligned(as: UInt32.self)
                var left = width
                var right = 0
                var top = height
                var bottom = 0
                for y in 0..<height {
                    for x in 0..<width {
                        let pixel = bytes.loadUnaligned(fromByteOffset: 4 * (y * width + x), as: UInt32.self)
                        if pixel == blank { continue }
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
