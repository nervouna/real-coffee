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
            surface.backgroundColor = .secondarySystemGroupedBackground
            surface.clipsToBounds = false
            surface.frame = view.bounds
            view.addSubview(surface)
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
            if host.view.superview === view { host.view.frame = view.bounds }
        }

        private func capture(_ token: Int32) {
            var request: UInt64 = 0
            guard notify_get_state(token, &request) == NOTIFY_STATUS_OK,
                  request == 8 || request == 128, Int(request) == length.wrappedValue,
                  stepperRange == 8...128, handled.insert(request).inserted,
                  let surface = host.view, let window = surface.window,
                  let region = Anchor.region(kind, on: surface),
                  let result = GeneratorReviewPlane.capture(surface, region: region, in: window),
                  let directory = iOSGeneratorReviewFixture.directory(binding: binding) else { return }
            let coordinates = result.frame.map(String.init).joined(separator: ":")
            let prefix = "isolated-plane-v1:\(binding):\(request):\(kind.rawValue):\(coordinates):"
            let proof = prefix + hexDigest(Data(prefix.utf8) + result.raster)
            let ink = result.ink.map(String.init).joined(separator: ":")
            let list = result.list.map(String.init).joined(separator: ":")
            let witness = hexDigest(Data("\(proof):\(ink):\(list)".utf8))
            let record = Record(raster: result.raster, proof: proof, frame: result.frame, ink: result.ink,
                                list: result.list, witness: witness)
            guard let data = try? JSONEncoder().encode(record) else { return }
            let destination = directory.appendingPathComponent("\(request)-\(kind.rawValue)")
            guard !FileManager.default.fileExists(atPath: destination.path) else { return }
            try? data.write(to: destination, options: .atomic)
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

        static func region(_ kind: Kind, on surface: UIView) -> CGRect? {
            let bounds = surface.bounds
            guard kind == .stepper else { return bounds }
            var ancestor = surface.superview
            while let view = ancestor {
                let content = (view as? UICollectionViewCell)?.contentView ?? (view as? UITableViewCell)?.contentView
                if let content, surface.isDescendant(of: content) {
                    let row = content.convert(content.bounds, to: surface)
                    guard row.contains(bounds) else { return nil }
                    return CGRect(x: bounds.minX, y: row.minY, width: bounds.width, height: row.height)
                }
                ancestor = view.superview
            }
            return nil
        }

        override var accessibilityFrame: CGRect {
            get {
                guard let surface, surface.window != nil, let rect = Self.region(kind, on: surface) else { return .zero }
                let x = corner ? rect.maxX - 1 : rect.minX
                let y = corner ? rect.maxY - 1 : rect.minY
                return UIAccessibility.convertToScreenCoordinates(CGRect(x: x, y: y, width: 1, height: 1), in: surface)
            }
            set { super.accessibilityFrame = newValue }
        }
    }
}

@MainActor
private enum GeneratorReviewPlane {
    private static let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
    private static let scale = CGAffineTransform(scaleX: 3, y: 3)
    private static let band = 9

    struct Capture {
        let raster: Data
        let frame: [Int]
        let ink: [Int]
        let list: [Int]
    }

    static func capture(_ surface: UIView, region: CGRect, in window: UIWindow) -> Capture? {
        guard let scene = window.windowScene, scene.activationState == .foregroundActive,
              window.isKeyWindow, scene.windows.filter({ !$0.isHidden && $0.alpha > 0 }) == [window],
              scene.screen.scale == 3, scene.screen.bounds == screen, window.bounds == screen,
              window.convert(window.bounds, to: scene.screen.coordinateSpace) == screen,
              let parent = surface.superview, parent.subviews.first === surface,
              let background = surface.backgroundColor?.resolvedColor(with: surface.traitCollection),
              background.cgColor.alpha == 1, let list = visibleList(surface, region: region, in: window)
        else { return nil }
        let frame = surface.convert(region, to: window).applying(scale).integral
        let padded = frame.insetBy(dx: -CGFloat(band), dy: -CGFloat(band))
        let position = surface.convert(surface.bounds, to: window)
        let middle = CGPoint(x: position.midX, y: position.midY)
        guard CGRect(x: 30, y: 780, width: 1146, height: 1587).contains(frame), !frame.isEmpty, frame.height <= 204,
              window.bounds.inset(by: window.safeAreaInsets).applying(scale).contains(padded),
              let hit = window.hitTest(middle, with: nil), hit === surface || hit.isDescendant(of: surface) || hit === parent,
              syntheticCasesPass, let reference = pixels(window, in: frame),
              let withoutControl = omission(of: surface, in: window, frame: frame),
              let isolated = isolate(surface, parent: parent, position: position, background: background,
                                     in: window, padded: padded),
              let restored = pixels(window, in: frame), restored.data == reference.data,
              surface.convert(surface.bounds, to: window) == position,
              let (raster, ink) = isolated.verified(margin: band, reference: reference, withoutControl: withoutControl),
              let compressed = compress(raster) else { return nil }
        let nativeInk = ink.offsetBy(dx: padded.minX, dy: padded.minY)
        return Capture(raster: compressed, frame: coordinates(frame), ink: coordinates(nativeInk), list: coordinates(list))
    }

    private static func visibleList(_ surface: UIView, region: CGRect, in window: UIWindow) -> CGRect? {
        var ancestor: UIView? = surface
        var list: CGRect?
        while let view = ancestor {
            let rect = surface.convert(region, to: view)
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

    private static func omission(of surface: UIView, in window: UIWindow, frame: CGRect) -> Raster? {
        surface.isHidden = true
        defer { surface.isHidden = false }
        let raster = pixels(window, in: frame)
        return surface.isHidden ? raster : nil
    }

    private static func isolate(
        _ surface: UIView, parent: UIView, position: CGRect, background: UIColor, in window: UIWindow, padded: CGRect
    ) -> Raster? {
        let original = (window.layer.sublayers ?? []).map { ($0, $0.isHidden) }
        let location = surface.frame
        let plane = UIView(frame: window.bounds)
        plane.isUserInteractionEnabled = false
        plane.backgroundColor = background
        plane.isOpaque = true
        window.addSubview(plane)
        plane.addSubview(surface)
        surface.frame = position
        setHidden(original.map { ($0.0, true) })
        defer {
            parent.insertSubview(surface, at: 0)
            surface.frame = location
            plane.removeFromSuperview()
            setHidden(original)
        }
        func ownsVisibleSource() -> Bool {
            plane.subviews == [surface] && soleVisiblePlane(plane.layer, containing: surface.layer, in: window.layer)
                && plane.frame == window.bounds && surface.frame == position && !surface.isHidden
        }
        guard ownsVisibleSource() else { return nil }
        let raster = pixels(plane, in: padded)
        return ownsVisibleSource() ? raster : nil
    }

    private static func setHidden(_ states: [(CALayer, Bool)]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (layer, hidden) in states { layer.isHidden = hidden }
        CATransaction.commit()
    }

    private static func soleVisiblePlane(_ plane: CALayer, containing surface: CALayer, in root: CALayer) -> Bool {
        plane.sublayers == [surface] && root.sublayers?.filter({ !$0.isHidden }) == [plane]
    }

    private static func pixels(_ source: UIView, in frame: CGRect) -> Raster? {
        let width = Int(frame.width)
        let height = Int(frame.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: ceil(frame.width / 3), height: ceil(frame.height / 3))
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        var complete = false
        let image = renderer.image { _ in
            complete = source.drawHierarchy(in: source.bounds.offsetBy(dx: -frame.minX / 3, dy: -frame.minY / 3),
                                            afterScreenUpdates: true)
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
        let root = CALayer()
        let plane = CALayer()
        let controlLayer = CALayer()
        let foreignLayers = [CALayer(), CAShapeLayer(), CAReplicatorLayer()]
        root.addSublayer(plane)
        plane.addSublayer(controlLayer)
        for layer in foreignLayers {
            root.addSublayer(layer)
            guard !soleVisiblePlane(plane, containing: controlLayer, in: root) else { return false }
            layer.isHidden = true
            guard soleVisiblePlane(plane, containing: controlLayer, in: root) else { return false }
            plane.addSublayer(layer)
            guard !soleVisiblePlane(plane, containing: controlLayer, in: root) else { return false }
            layer.removeFromSuperlayer()
        }
        guard !soleVisiblePlane(plane, containing: controlLayer, in: CALayer()) else { return false }
        let white = Data([255, 255, 255, 255])
        let black = Data([0, 0, 0, 255])
        let privatePixel = Data([9, 123, 55, 255])
        let blank = Raster(data: white + white + white, width: 3, height: 1)
        let control = Raster(data: white + black + white, width: 3, height: 1)
        let reference = Raster(data: black, width: 1, height: 1)
        let omission = Raster(data: white, width: 1, height: 1)
        let isolated = Raster(data: blank.data + control.data + blank.data, width: 3, height: 3)
        let overflow = Raster(data: control.data + control.data + blank.data, width: 3, height: 3)
        let obstructed = Raster(data: privatePixel, width: 1, height: 1)
        return isolated.verified(margin: 1, reference: reference, withoutControl: omission) != nil
            && isolated.verified(margin: 1, reference: obstructed, withoutControl: omission) == nil
            && isolated.verified(margin: 1, reference: reference, withoutControl: reference) == nil
            && overflow.verified(margin: 1, reference: reference, withoutControl: omission) == nil
    }()

    private struct Raster {
        let data: Data
        let width: Int
        let height: Int

        func verified(margin: Int, reference: Raster, withoutControl: Raster) -> (Data, CGRect)? {
            let inkLimit = CGRect(x: margin, y: margin, width: width - 2 * margin, height: height - 2 * margin)
            guard let ink = ink(), inkLimit.contains(ink), let raster = cropped(margin: margin),
                  raster == reference.data, withoutControl.data.count == raster.count else { return nil }
            let blank = data.prefix(4)
            for offset in stride(from: 0, to: raster.count, by: 4) {
                let range = offset..<offset + 4
                let pixel = raster[range]
                if pixel != blank && pixel == withoutControl.data[range] { return nil }
            }
            return (raster, ink)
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

        private func cropped(margin: Int) -> Data? {
            guard width > 2 * margin, height > 2 * margin else { return nil }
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
