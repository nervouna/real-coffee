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
        private let farCorner = UIView()

        init(content: Content, proof: Proof) {
            host = UIHostingController(rootView: content)
            self.proof = proof
            super.init(nibName: nil, bundle: nil)
            farCorner.isOpaque = false
            farCorner.isUserInteractionEnabled = false
            farCorner.isAccessibilityElement = true
            farCorner.accessibilityIdentifier = "generatorReviewCorner-\(proof.kind.rawValue)"
            farCorner.accessibilityLabel = "Generator control corner"
        }

        required init?(coder: NSCoder) { return nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            host.safeAreaRegions = []
            guard let surface = host.view else { return }
            addChild(host)
            surface.backgroundColor = .secondarySystemGroupedBackground
            surface.clipsToBounds = true
            surface.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(surface)
            host.didMove(toParent: self)
            proof.surface = surface
            for marker in [proof, farCorner] {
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

    final class Proof: UIView {
        weak var surface: UIView?
        var length: Binding<Int>
        let kind: Kind
        private let stepperRange: ClosedRange<Int>
        private let binding: String
        private let requestToken: Int32?
        private var lastRequest: UInt64 = 0
        private var response: String?

        init(kind: Kind, binding: String, length: Binding<Int>, stepperRange: ClosedRange<Int>) {
            self.kind = kind
            self.binding = binding
            self.length = length
            self.stepperRange = stepperRange
            var token: Int32 = 0
            let name = "io.damao.realcoffee.generator-review.\(binding)"
            requestToken = notify_register_check(name, &token) == NOTIFY_STATUS_OK ? token : nil
            super.init(frame: .zero)
            isOpaque = false
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "generatorReviewProof-\(kind.rawValue)"
            accessibilityLabel = "Isolated generator control render"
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
                    response = nil
                    let proof = controlProof(value: value)
                    response = "\(request):\(proof)"
                }
                return response
            }
            set {}
        }

        private func visible(_ surface: UIView) -> Bool {
            var ancestor: UIView? = surface
            while let view = ancestor {
                guard !view.isHidden, view.alpha == 1, view.transform.isIdentity,
                      CATransform3DIsIdentity(view.layer.transform), CATransform3DIsIdentity(view.layer.sublayerTransform),
                      view.layer.mask == nil else { return false }
                if view.clipsToBounds && !view.bounds.contains(surface.convert(surface.bounds, to: view)) {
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

        private func controlProof(value: Int) -> String {
            guard let surface, let window = surface.window, let scene = window.windowScene,
                  scene.activationState == .foregroundActive, window.isKeyWindow else { return "app-visibility" }
            guard !scene.windows.contains(where: { $0 !== window && !$0.isHidden && $0.alpha > 0 })
            else { return "foreign-window" }
            guard surface.bounds.origin == .zero,
                  scene.screen.scale == 3, scene.screen.bounds == CGRect(x: 0, y: 0, width: 402, height: 874)
            else { return "surface-bounds" }
            let inWindow = surface.convert(surface.bounds, to: window)
            guard window.bounds.inset(by: window.safeAreaInsets).contains(inWindow), visible(surface)
            else { return "surface-visibility" }
            let onScreen = window.convert(inWindow, to: scene.screen.coordinateSpace)
            let native = onScreen.applying(CGAffineTransform(scaleX: 3, y: 3))
            let frame = native.integral
            guard !frame.isEmpty, CGRect(x: 30, y: 780, width: 1146, height: 1587).contains(frame),
                  abs(native.width - surface.bounds.width * 3) < 0.001,
                  abs(native.height - surface.bounds.height * 3) < 0.001, frame.height <= 204
            else { return "surface-bounds" }
            guard unobstructed(surface, in: window, rect: inWindow) else { return "surface-obstruction" }
            let raster = isolatedRaster(surface, native: native, frame: frame)
            if kind == .stepper {
                let canIncrement = value < stepperRange.upperBound
                let canDecrement = value > stepperRange.lowerBound
                guard stepperRange == 8...128, stepperRange.contains(value),
                      (value == 8 && canIncrement && !canDecrement) || (value == 128 && canDecrement && !canIncrement)
                else { return "surface-stepper-range" }
            }
            switch raster {
            case .failure: return "raster"
            case let .overflow(host, ink): return "ink-overflow:\(coordinates(host)):\(coordinates(ink))"
            case let .pixels(ink, data):
                let prefix = "isolated-v2:\(binding):\(value):\(kind.rawValue):\(coordinates(frame)):"
                let digest = hexDigest(Data(prefix.utf8) + data)
                let visual = coordinates(ink)
                let witness = hexDigest(Data("\(prefix)\(digest):\(visual)".utf8))
                return "\(prefix)\(digest):\(data.base64EncodedString()):\(visual):\(witness)"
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

        private func isolatedRaster(_ surface: UIView, native: CGRect, frame: CGRect) -> Raster {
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
            bitmap.translateBy(x: native.minX, y: CGFloat(height) - native.minY)
            bitmap.scaleBy(x: 3, y: -3)
            let layer = surface.layer
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let clipped = layer.masksToBounds
            layer.masksToBounds = false
            layer.render(in: bitmap)
            layer.masksToBounds = clipped
            CATransaction.commit()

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
