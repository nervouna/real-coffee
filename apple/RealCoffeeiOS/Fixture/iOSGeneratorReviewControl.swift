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
    let length: Int

    func makeUIViewController(context: Context) -> Controller {
        Controller(content: content, key: kind.rawValue, binding: binding)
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

        init(content: Content, key: String, binding: String) {
            host = UIHostingController(rootView: content)
            proof = Proof(key: key, binding: binding)
            super.init(nibName: nil, bundle: nil)
            farCorner.isOpaque = false
            farCorner.isUserInteractionEnabled = false
            farCorner.isAccessibilityElement = true
            farCorner.accessibilityIdentifier = "generatorReviewCorner-\(key)"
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
        var length = 0
        private let key: String
        private let binding: String
        private let requestToken: Int32?
        private var lastRequest: UInt64 = 0
        private var response: String?

        init(key: String, binding: String) {
            self.key = key
            self.binding = binding
            var token: Int32 = 0
            let name = "io.damao.realcoffee.generator-review.\(binding)"
            requestToken = notify_register_check(name, &token) == NOTIFY_STATUS_OK ? token : nil
            super.init(frame: .zero)
            isOpaque = false
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "generatorReviewProof-\(key)"
            accessibilityLabel = "Isolated generator control render"
        }

        required init?(coder: NSCoder) { return nil }

        deinit {
            if let requestToken { _ = notify_cancel(requestToken) }
        }

        override var accessibilityValue: String? {
            get {
                guard length == 8 || length == 128 else { return nil }
                guard let requestToken else { return "capture-channel" }
                var request: UInt64 = 0
                guard notify_get_state(requestToken, &request) == NOTIFY_STATUS_OK else { return "capture-channel" }
                switch (length, request) {
                case (8, 1), (8, 2), (128, 3), (128, 4):
                    break
                default:
                    return nil
                }
                if request != lastRequest {
                    lastRequest = request
                    response = nil
                    let proof = controlProof()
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

        private func controlProof() -> String {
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
            guard let raster = isolatedRaster(surface, native: native, frame: frame) else { return "raster" }
            let coordinates = [frame.minX, frame.minY, frame.maxX, frame.maxY].map { String(Int($0)) }
            let prefix = "isolated-v2:\(binding):\(length):\(key):\(coordinates.joined(separator: ":")):"
            let digest = SHA256.hash(data: Data(prefix.utf8) + raster).map { String(format: "%02x", $0) }.joined()
            return prefix + digest + ":" + raster.base64EncodedString()
        }

        private func isolatedRaster(_ surface: UIView, native: CGRect, frame: CGRect) -> Data? {
            let width = Int(frame.width)
            let height = Int(frame.height)
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let color = CGColorSpace(name: CGColorSpace.sRGB),
                  let background = surface.backgroundColor?.resolvedColor(with: surface.traitCollection),
                  let bitmap = CGContext(
                      data: nil, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: width * 4, space: color, bitmapInfo: format
                  ), let bytes = bitmap.data else { return nil }
            bitmap.setFillColor(background.cgColor)
            bitmap.fill(CGRect(origin: .zero, size: frame.size))
            bitmap.translateBy(x: native.minX - frame.minX, y: frame.maxY - native.minY)
            bitmap.scaleBy(x: 3, y: -3)
            surface.layer.render(in: bitmap)
            var compressed = Data(count: 45_000)
            let byteCount = compressed.withUnsafeMutableBytes { buffer -> Int in
                guard let destination = buffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    destination, buffer.count, bytes.assumingMemoryBound(to: UInt8.self),
                    width * height * 4, nil, COMPRESSION_ZLIB
                )
            }
            guard byteCount > 0 else { return nil }
            return compressed.prefix(byteCount)
        }
    }
}
#endif
