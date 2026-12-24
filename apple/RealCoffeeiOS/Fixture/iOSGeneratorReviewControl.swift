#if DEBUG && targetEnvironment(simulator)
import Compression
import CryptoKit
import SwiftUI
import UIKit
import notify

enum iOSGeneratorReviewFixture {
    static var binding: String? {
        guard iOSUITestFixture.isActive, !iOSUITestFixture.isLong,
              let binding = ProcessInfo.processInfo.environment["RC_GENERATOR_REVIEW"],
              binding.utf8.count == 64, binding.utf8.allSatisfy(Self.isLowerHex)
        else { return nil }
        return binding
    }

    static func directory(binding: String) -> URL? {
        guard let root = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"], root.hasPrefix("/")
        else { return nil }
        return URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent("realcoffee-generator-review-\(binding)", isDirectory: true)
    }

    private static func isLowerHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (97...102).contains(byte)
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
        Controller(content: content, proof: Proof(kind: kind, binding: binding, length: length, stepperRange: stepperRange))
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.host.rootView = content
        controller.proof.length = length
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController controller: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let fit = controller.host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: fit.height)
    }

    final class Controller: UIViewController {
        let host: UIHostingController<Content>
        let proof: Proof
        private let farCorner: Anchor

        init(content: Content, proof: Proof) {
            host = UIHostingController(rootView: content)
            self.proof = proof
            farCorner = Anchor(kind: proof.kind, isCorner: true)
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { return nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            host.safeAreaRegions = []
            guard let surface = host.view else { return }
            addChild(host)
            surface.backgroundColor = .secondarySystemGroupedBackground
            surface.clipsToBounds = false
            surface.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(surface)
            host.didMove(toParent: self)
            for marker in [proof, farCorner] {
                marker.surface = surface
                marker.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(marker)
                marker.widthAnchor.constraint(equalToConstant: 1).isActive = true
                marker.heightAnchor.constraint(equalToConstant: 1).isActive = true
            }
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                surface.topAnchor.constraint(equalTo: view.topAnchor),
                surface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                proof.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
                proof.topAnchor.constraint(equalTo: surface.topAnchor),
                farCorner.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
                farCorner.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            ])
        }
    }

    class Anchor: UIView {
        weak var surface: UIView?
        let kind: Kind
        private let isCorner: Bool

        init(kind: Kind, isCorner: Bool) {
            self.kind = kind
            self.isCorner = isCorner
            super.init(frame: .zero)
            isOpaque = false
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            let marker = isCorner ? "generatorReviewCorner" : "generatorReviewProof"
            accessibilityIdentifier = "\(marker)-\(kind.rawValue)"
            accessibilityLabel = isCorner ? "Generator control corner" : "Isolated generator control render"
        }

        required init?(coder: NSCoder) { return nil }

        func region(on surface: UIView) -> CGRect? {
            let bounds = surface.bounds
            guard kind == .stepper else { return bounds }
            var ancestor = surface.superview
            while let view = ancestor {
                let contentView = (view as? UICollectionViewCell)?.contentView ?? (view as? UITableViewCell)?.contentView
                if let contentView {
                    guard surface.isDescendant(of: contentView) else { return nil }
                    let row = contentView.convert(contentView.bounds, to: surface)
                    guard row.contains(bounds) else { return nil }
                    return CGRect(x: bounds.minX, y: row.minY, width: bounds.width, height: row.height)
                }
                ancestor = view.superview
            }
            return nil
        }

        override var accessibilityFrame: CGRect {
            get {
                guard let surface, let region = region(on: surface), surface.window != nil else { return .zero }
                let x = isCorner ? region.maxX - 1 : region.minX
                let y = isCorner ? region.maxY - 1 : region.minY
                let rect = CGRect(x: x, y: y, width: 1, height: 1)
                return UIAccessibility.convertToScreenCoordinates(rect, in: surface)
            }
            set { super.accessibilityFrame = newValue }
        }
    }

    final class Proof: Anchor {
        var length: Binding<Int>
        private let stepperRange: ClosedRange<Int>
        private let binding: String
        private let requestToken: Int32?
        private var lastRequest: UInt64 = 0
        private var response: String?

        init(kind: Kind, binding: String, length: Binding<Int>, stepperRange: ClosedRange<Int>) {
            self.binding = binding
            self.length = length
            self.stepperRange = stepperRange
            var token: Int32 = 0
            let name = "io.damao.realcoffee.generator-review.\(binding)"
            requestToken = notify_register_check(name, &token) == NOTIFY_STATUS_OK ? token : nil
            super.init(kind: kind, isCorner: false)
        }

        required init?(coder: NSCoder) { return nil }

        deinit {
            if let requestToken { _ = notify_cancel(requestToken) }
        }

        override var accessibilityValue: String? {
            get {
                let value = length.wrappedValue
                guard value == 8 || value == 128 else { return nil }
                guard let requestToken else { return "capture-channel" }
                var request: UInt64 = 0
                guard notify_get_state(requestToken, &request) == NOTIFY_STATUS_OK else { return "capture-channel" }
                switch (value, request) {
                case (8, 1), (8, 2), (128, 3), (128, 4):
                    break
                default:
                    return nil
                }
                if request != lastRequest {
                    lastRequest = request
                    response = "\(request):\(controlProof(value: value, request: request))"
                }
                return response
            }
            set {}
        }

        private func visible(_ surface: UIView, region: CGRect) -> Bool {
            var ancestor: UIView? = surface
            while let view = ancestor {
                guard !view.isHidden, view.alpha == 1, view.transform.isIdentity,
                      CATransform3DIsIdentity(view.layer.transform), CATransform3DIsIdentity(view.layer.sublayerTransform),
                      view.layer.mask == nil else { return false }
                let clips = view.clipsToBounds || view.layer.masksToBounds
                if clips && !view.bounds.contains(surface.convert(region, to: view)) {
                    return false
                }
                ancestor = view.superview
            }
            return true
        }

        private func unobstructed(_ surface: UIView, in window: UIWindow, rect: CGRect) -> Bool {
            let fractions: [CGFloat] = [0.05, 0.5, 0.95]
            for x in fractions {
                for y in fractions {
                    let point = CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
                    guard let hit = window.hitTest(point, with: nil),
                          hit === surface || hit.isDescendant(of: surface) || surface.isDescendant(of: hit)
                    else { return false }
                }
            }
            return true
        }

        private func controlProof(value: Int, request: UInt64) -> String {
            guard let surface, let window = surface.window, let scene = window.windowScene,
                  scene.activationState == .foregroundActive, window.isKeyWindow else { return "app-visibility" }
            guard !scene.windows.contains(where: { $0 !== window && !$0.isHidden && $0.alpha > 0 })
            else { return "foreign-window" }
            guard surface.bounds.origin == .zero,
                  scene.screen.scale == 3, scene.screen.bounds == CGRect(x: 0, y: 0, width: 402, height: 874)
            else { return "surface-bounds" }
            guard let region = region(on: surface) else { return "surface-row" }
            let inWindow = surface.convert(region, to: window)
            guard window.bounds.inset(by: window.safeAreaInsets).contains(inWindow), visible(surface, region: region)
            else { return "surface-visibility" }
            let onScreen = window.convert(inWindow, to: scene.screen.coordinateSpace)
            let scale = CGAffineTransform(scaleX: 3, y: 3)
            let native = onScreen.applying(scale)
            let surfaceOrigin = surface.convert(CGPoint.zero, to: window)
            let origin = window.convert(surfaceOrigin, to: scene.screen.coordinateSpace).applying(scale)
            let frame = native.integral
            guard !frame.isEmpty, CGRect(x: 30, y: 780, width: 1146, height: 1587).contains(frame),
                  abs(native.width - region.width * 3) < 0.001,
                  abs(native.height - region.height * 3) < 0.001, frame.height <= 204
            else { return "surface-bounds" }
            guard unobstructed(surface, in: window, rect: inWindow) else { return "surface-obstruction" }
            if kind == .stepper {
                let canIncrement = value < stepperRange.upperBound
                let canDecrement = value > stepperRange.lowerBound
                guard stepperRange == 8...128, stepperRange.contains(value),
                      (value == 8 && canIncrement && !canDecrement) || (value == 128 && canDecrement && !canIncrement)
                else { return "surface-stepper-range" }
            }
            switch isolatedRaster(surface, origin: origin, native: native, frame: frame) {
            case .failure: return "raster"
            case let .overflow(host, ink): return "ink-overflow:\(coordinates(host)):\(coordinates(ink))"
            case let .pixels(ink, data):
                let prefix = "isolated-v2:\(binding):\(value):\(kind.rawValue):\(coordinates(frame)):"
                let digest = hexDigest(Data(prefix.utf8) + data)
                let visual = coordinates(ink)
                let witness = hexDigest(Data("\(prefix)\(digest):\(visual)".utf8))
                guard let directory = iOSGeneratorReviewFixture.directory(binding: binding) else { return "proof-transport" }
                let destination = directory.appendingPathComponent("\(request)-\(kind.rawValue)")
                do {
                    try data.write(to: destination, options: .withoutOverwriting)
                } catch {
                    return "proof-transport"
                }
                return "\(prefix)\(digest):\(visual):\(witness)"
            }
        }

        private func hexDigest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        private func coordinates(_ frame: CGRect) -> String {
            [frame.minX, frame.minY, frame.maxX, frame.maxY].map { String(Int($0)) }.joined(separator: ":")
        }

        private enum Raster {
            case failure
            case overflow(host: CGRect, ink: CGRect)
            case pixels(CGRect, Data)
        }

        private func isolatedRaster(_ surface: UIView, origin: CGPoint, native: CGRect, frame: CGRect) -> Raster {
            let width = 1206
            let height = 2622
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let color = CGColorSpace(name: CGColorSpace.sRGB),
                  let background = surface.backgroundColor?.resolvedColor(with: surface.traitCollection),
                  let bitmap = CGContext(
                      data: nil, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: width * 4, space: color, bitmapInfo: format
                  ), let bytes = bitmap.data else { return .failure }
            bitmap.setFillColor(background.cgColor)
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let pixels = bytes.assumingMemoryBound(to: UInt32.self)
            let blank = pixels[0]
            bitmap.translateBy(x: origin.x, y: CGFloat(height) - origin.y)
            bitmap.scaleBy(x: 3, y: -3)
            surface.layer.render(in: bitmap)

            var left = width
            var top = height
            var right = 0
            var bottom = 0
            for y in 0..<height {
                let row = pixels + y * width
                for x in 0..<width where row[x] != blank {
                    left = min(left, x)
                    right = max(right, x + 1)
                    top = min(top, y)
                    bottom = y + 1
                }
            }
            guard left < right, top < bottom else { return .failure }
            let ink = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            let inside = CGRect(
                x: ceil(native.minX), y: ceil(native.minY),
                width: floor(native.maxX) - ceil(native.minX), height: floor(native.maxY) - ceil(native.minY)
            )
            guard inside.contains(ink) else { return .overflow(host: inside, ink: ink) }

            var rgba = Data()
            rgba.reserveCapacity(Int(frame.width * frame.height) * 4)
            let rowWidth = Int(frame.width)
            for y in Int(frame.minY)..<Int(frame.maxY) {
                let row = pixels + y * width + Int(frame.minX)
                let alphaMask = UInt32(bigEndian: 0xff)
                guard (0..<rowWidth).allSatisfy({ row[$0] & alphaMask == alphaMask }) else { return .failure }
                row.withMemoryRebound(to: UInt8.self, capacity: rowWidth * 4) { bytes in
                    rgba.append(bytes, count: rowWidth * 4)
                }
            }
            var compressed = Data(count: 45_000)
            let byteCount = compressed.withUnsafeMutableBytes { buffer -> Int in
                rgba.withUnsafeBytes { source -> Int in
                    guard let destination = buffer.bindMemory(to: UInt8.self).baseAddress,
                          let data = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_encode_buffer(destination, buffer.count, data, source.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard byteCount > 0 else { return .failure }
            return .pixels(ink, compressed.prefix(byteCount))
        }
    }
}
#endif
