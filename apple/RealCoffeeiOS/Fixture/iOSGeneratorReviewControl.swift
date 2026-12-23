#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import SwiftUI
import UIKit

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

        init(content: Content, key: String, binding: String) {
            host = UIHostingController(rootView: content)
            proof = Proof(key: key, binding: binding)
            super.init(nibName: nil, bundle: nil)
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
            proof.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(proof)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                surface.topAnchor.constraint(equalTo: view.topAnchor),
                surface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                proof.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
                proof.topAnchor.constraint(equalTo: surface.topAnchor),
                proof.widthAnchor.constraint(equalToConstant: 1),
                proof.heightAnchor.constraint(equalToConstant: 1),
            ])
        }
    }

    final class Proof: UIView {
        weak var surface: UIView?
        var length = 0
        private let key: String
        private let binding: String

        init(key: String, binding: String) {
            self.key = key
            self.binding = binding
            super.init(frame: .zero)
            isOpaque = false
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "generatorReviewProof-\(key)"
            accessibilityLabel = "Generator control proof"
        }

        required init?(coder: NSCoder) { return nil }

        override var accessibilityValue: String? {
            get { controlProof() }
            set {}
        }

        private func controlProof() -> String? {
            guard length == 8 || length == 128, let surface, surface.bounds.origin == .zero,
                  let window = surface.window,
                  let scene = window.windowScene, scene.activationState == .foregroundActive,
                  scene.screen.scale == 3, scene.screen.bounds == CGRect(x: 0, y: 0, width: 402, height: 874),
                  let color = CGColorSpace(name: CGColorSpace.sRGB)
            else { return nil }
            let inWindow = surface.convert(surface.bounds, to: window)
            let onScreen = window.convert(inWindow, to: scene.screen.coordinateSpace)
            let native = onScreen.applying(CGAffineTransform(scaleX: 3, y: 3))
            let frame = native.integral
            let interior = frame.insetBy(dx: 3, dy: 3)
            guard CGRect(x: 0, y: 0, width: 1206, height: 2622).contains(frame),
                  abs(native.width - surface.bounds.width * 3) < 0.001,
                  abs(native.height - surface.bounds.height * 3) < 0.001,
                  !interior.isEmpty, interior.height <= 198
            else { return nil }
            let width = Int(interior.width)
            let height = Int(interior.height)
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let bitmap = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: color, bitmapInfo: format
            ), let bytes = bitmap.data else { return nil }
            bitmap.translateBy(x: native.minX - interior.minX, y: interior.maxY - native.minY)
            bitmap.scaleBy(x: 3, y: -3)
            surface.layer.render(in: bitmap)
            let coordinates = [frame.minX, frame.minY, frame.maxX, frame.maxY].map { String(Int($0)) }
            let prefix = "isolated-v1:\(binding):\(length):\(key):\(coordinates.joined(separator: ":")):"
            var digest = SHA256()
            digest.update(data: Data(prefix.utf8))
            digest.update(data: Data(bytes: bytes, count: width * height * 4))
            return prefix + digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}
#endif
