#if DEBUG && targetEnvironment(simulator)
import Compression
import CryptoKit
import Darwin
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

@MainActor
private enum GeneratorLayerOrder {
    static let syntheticCasesPass: Bool = {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let root = CALayer()
        let row = CALayer()
        let control = CALayer()
        let backdrop = CALayer()
        let overlay = CALayer()
        let area = CGRect(x: 0, y: 0, width: 80, height: 80)
        let ink = CGRect(x: 12, y: 12, width: 20, height: 20)
        for layer in [root, row, control, backdrop] { layer.frame = area }
        backdrop.backgroundColor = UIColor.white.cgColor
        overlay.backgroundColor = UIColor.black.cgColor
        root.addSublayer(backdrop)
        root.addSublayer(row)
        row.addSublayer(control)
        @MainActor
        func rejection() -> Set<Rejection> { obstructions(ink, from: control, through: root, within: root, in: root) }

        guard rejection().isEmpty else { return false }
        root.addSublayer(overlay)
        overlay.frame = ink.offsetBy(dx: 40, dy: 0)
        guard rejection().isEmpty else { return false }
        overlay.frame = ink.offsetBy(dx: 10, dy: 0)
        guard rejection() == [.siblingBackground] else { return false }
        overlay.removeFromSuperlayer()
        backdrop.zPosition = 1
        guard rejection() == [.siblingBackground] else { return false }
        backdrop.zPosition = 0
        row.borderColor = UIColor.black.cgColor
        row.borderWidth = 16
        guard rejection() == [.branchBorder] else { return false }
        row.borderWidth = 0
        row.bounds.size = CGSize(width: 32, height: 32)
        row.masksToBounds = true
        guard rejection().isEmpty else { return false }
        row.bounds.size.width = 31
        guard rejection() == [.branchClip] else { return false }
        row.frame = area
        row.masksToBounds = false

        let wrapper = CALayer()
        wrapper.frame = area
        wrapper.backgroundColor = UIColor.clear.cgColor
        root.addSublayer(wrapper)
        guard rejection().isEmpty else { return false }
        wrapper.addSublayer(overlay)
        guard rejection() == [.siblingBackground] else { return false }
        wrapper.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
        guard rejection() == [.siblingBackground] else { return false }
        wrapper.masksToBounds = true
        guard rejection().isEmpty else { return false }
        wrapper.shadowOpacity = 1
        guard rejection() == [.siblingShadow] else { return false }
        wrapper.shadowOpacity = 0
        wrapper.shouldRasterize = true
        guard rejection() == [.siblingRasterization] else { return false }
        wrapper.removeFromSuperlayer()

        let shape = CAShapeLayer()
        shape.frame = area
        shape.path = CGPath(rect: ink, transform: nil)
        shape.fillColor = UIColor.black.cgColor
        root.addSublayer(shape)
        guard rejection().contains(.siblingShape) else { return false }
        shape.removeFromSuperlayer()
        let effect = CAReplicatorLayer()
        effect.frame = area
        root.addSublayer(effect)
        guard rejection() == [.siblingSubclass] else { return false }
        effect.frame = ink.offsetBy(dx: 40, dy: 0)
        guard rejection() == [.siblingUnboundedSubclass] else { return false }
        effect.masksToBounds = true
        guard rejection().isEmpty else { return false }
        effect.shadowOpacity = 1
        row.mask = CALayer()
        row.shouldRasterize = true
        guard rejection() == [.branchMask, .branchRasterization, .siblingShadow, .siblingUnboundedSubclass]
        else { return false }
        row.mask = nil
        row.shouldRasterize = false
        effect.removeFromSuperlayer()
        let pending = CALayer()
        pending.frame = area
        root.addSublayer(pending)
        pending.setNeedsDisplay()
        guard rejection() == [.siblingDisplay] else { return false }
        pending.removeFromSuperlayer()

        control.transform = CATransform3DMakeTranslation(1, 0, 0)
        guard rejection() == [.branchGeometry] else { return false }
        control.transform = CATransform3DIdentity
        guard obstructions(ink, from: control, through: root, within: root, in: nil) == [.branchIdentity],
              obstructions(ink, from: control, through: root, within: overlay, in: root) == [.branchIdentity],
              obstructions(ink, from: control, through: CALayer(), within: root, in: root) == [.branchIdentity]
        else { return false }
        return windowComparisonPasses() && siblingSitesPass()
    }()

    private static func siblingSitesPass() -> Bool {
        let area = CGRect(x: 0, y: 0, width: 80, height: 80)
        let ink = CGRect(x: 12, y: 12, width: 20, height: 20)
        let list = UIView(frame: area)
        let row = UICollectionViewCell(frame: area)
        let other = UICollectionViewCell(frame: area.offsetBy(dx: 80, dy: 0))
        let reusable = UICollectionReusableView(frame: area.offsetBy(dx: 0, dy: 80))
        let control = UIView(frame: area)
        list.addSubview(row)
        row.contentView.addSubview(control)
        let overlay = CALayer()
        overlay.frame = ink
        overlay.backgroundColor = UIColor.black.cgColor
        row.contentView.layer.addSublayer(overlay)
        for view in [other, reusable] {
            view.layer.shadowOpacity = 1
            list.addSubview(view)
        }

        let result = audit(ink, from: control.layer, through: list.layer, within: list.layer, in: list.layer)
        return result.reasons.isSuperset(of: [.siblingBackground, .siblingShadow])
            && result.sites.isSuperset(of: ["so", "rd", "dd"])
    }()

    private static func windowComparisonPasses() -> Bool {
        let window = CALayer()
        window.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let list = CALayer()
        list.frame = CGRect(x: 5, y: 7, width: 80, height: 80)
        window.addSublayer(list)
        let control = CALayer()
        control.frame = list.bounds
        control.backgroundColor = UIColor.white.cgColor
        list.addSublayer(control)
        let ink = CGRect(x: 10, y: 10, width: 20, height: 20)
        let mark = CALayer()
        mark.frame = ink
        mark.backgroundColor = UIColor.black.cgColor
        control.addSublayer(mark)

        guard let reference = GeneratorReviewRaster.bitmap(width: 300, height: 300) else { return false }
        GeneratorReviewRaster.render(control, into: reference, origin: CGPoint(x: 15, y: 21))
        let screenInk = CGRect(x: 45, y: 51, width: 60, height: 60)
        @MainActor
        func matches() -> Bool { GeneratorReviewRaster.compare(screenInk, reference: reference, window: window) == .equal }
        @MainActor
        func ordered() -> Bool { obstructions(ink, from: control, through: window, within: list, in: window).isEmpty }

        guard ordered(), matches(),
              GeneratorReviewRaster.compare(screenInk, reference: reference, window: nil) == .unavailable
        else { return false }
        let chrome = CALayer()
        chrome.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        chrome.backgroundColor = UIColor.red.cgColor
        window.addSublayer(chrome)
        guard ordered(), matches() else { return false }
        chrome.frame = CGRect(x: 15, y: 17, width: 1.0 / 3, height: 1.0 / 3)
        guard ordered(), GeneratorReviewRaster.compare(screenInk, reference: reference, window: window) == .different
        else { return false }
        chrome.backgroundColor = UIColor.black.cgColor
        guard matches() else { return false }
        chrome.removeFromSuperlayer()
        chrome.frame = CGRect(x: 10, y: 10, width: 1, height: 1)
        list.addSublayer(chrome)
        return matches() && !ordered()
    }

    enum Rejection: String {
        case branchIdentity = "i"
        case branchPlacement = "p"
        case branchGeometry = "g"
        case branchAnimation = "a"
        case branchVisibility = "v"
        case branchMask = "m"
        case branchFilter = "f"
        case branchRasterization = "r"
        case branchSubclass = "s"
        case branchClip = "c"
        case branchBorder = "b"
        case siblingIdentity = "I"
        case siblingGeometry = "G"
        case siblingAnimation = "A"
        case siblingFilter = "F"
        case siblingRasterization = "R"
        case siblingShadow = "H"
        case siblingSubclass = "S"
        case siblingUnboundedSubclass = "U"
        case siblingContents = "C"
        case siblingUnboundedContents = "X"
        case siblingBackground = "B"
        case siblingBorder = "D"
        case siblingShape = "P"
        case siblingShapeGeometry = "Q"
        case siblingDisplay = "N"
    }

    struct Audit {
        let reasons: Set<Rejection>
        let sites: Set<String>
    }

    private enum ListItem {
        case cell(CALayer)
        case reusableView
    }

    private typealias SiblingRejection = @MainActor (CALayer, Bool?) -> Void

    static func audit(
        _ ink: CGRect, from surface: CALayer, through root: CALayer, within list: CALayer, in tree: CALayer?
    ) -> Audit {
        let controlItem = listItem(containing: surface, within: list)
        var sites = Set<String>()
        let reasons = obstructions(ink, from: surface, through: root, within: list, in: tree) { layer, overlaps in
            let site: String
            switch (listItem(containing: layer.model(), within: list), controlItem) {
            case let (.cell(cell)?, .cell(controlCell)?): site = cell === controlCell ? "s" : "r"
            case (.reusableView?, _): site = "d"
            default: site = "n"
            }
            let bounds = overlaps.map { $0 ? "o" : "d" } ?? "u"
            sites.insert(site + bounds)
        }
        return Audit(reasons: reasons, sites: sites)
    }

    private static func listItem(containing layer: CALayer, within list: CALayer) -> ListItem? {
        var ancestor: CALayer? = layer
        var item: ListItem?
        while let current = ancestor {
            if current === list { return item }
            if item == nil, let view = current.delegate as? UIView, view.layer === current {
                if view is UICollectionViewCell || view is UITableViewCell {
                    item = .cell(current)
                } else if view is UICollectionReusableView || view is UITableViewHeaderFooterView {
                    item = .reusableView
                }
            }
            ancestor = current.superlayer
        }
        return nil
    }

    private static func obstructions(
        _ ink: CGRect, from surface: CALayer, through root: CALayer, within list: CALayer, in tree: CALayer?,
        rejectedSibling: SiblingRejection = { _, _ in }
    ) -> Set<Rejection> {
        guard let tree, tree.model() === root else { return [.branchIdentity] }
        let presentation = tree !== root
        var models = [surface]
        while let layer = models.last, layer !== root {
            guard let parent = layer.superlayer else { return [.branchIdentity] }
            models.append(parent)
        }

        models.reverse()
        guard let listIndex = models.firstIndex(where: { $0 === list }), listIndex < models.count - 1 else {
            return [.branchIdentity]
        }
        var layers = [tree]
        var reasons = Set<Rejection>()
        for model in models.dropFirst() {
            let matches = (layers[layers.count - 1].sublayers ?? []).filter { $0.model() === model }
            guard matches.count == 1, let child = matches.first, (child !== model) == presentation else {
                reasons.insert(.branchIdentity)
                break
            }
            layers.append(child)
        }

        var region: CGRect? = layers.count == models.count ? ink : nil
        for (index, branch) in layers.enumerated().reversed() {
            if presentation && !samePlacement(branch, models[index]) {
                reasons.insert(.branchPlacement)
            }
            if !hasGeometry(branch) {
                reasons.insert(.branchGeometry)
                region = nil
            }
            if animating(branch) { reasons.insert(.branchAnimation) }
            if branch.isHidden || branch.opacity != 1 { reasons.insert(.branchVisibility) }
            if branch.mask != nil { reasons.insert(.branchMask) }
            if hasFilters(branch) { reasons.insert(.branchFilter) }
            if branch.shouldRasterize { reasons.insert(.branchRasterization) }
            if branch is CAReplicatorLayer || branch is CAEmitterLayer { reasons.insert(.branchSubclass) }

            guard let local = region else { continue }
            if branch.masksToBounds && !insideRoundedBounds(local, of: branch, inset: 0) { reasons.insert(.branchClip) }
            if borderPaints(branch, over: local) { reasons.insert(.branchBorder) }
            guard index > 0 else { continue }
            let parent = layers[index - 1]
            region = nil
            guard hasGeometry(parent) else { continue }
            let converted = branch.convert(local, to: parent)
            guard finite(converted) else {
                reasons.insert(.branchGeometry)
                continue
            }
            region = converted
            guard index > listIndex else { continue }
            guard let siblings = parent.sublayers,
                  let position = siblings.firstIndex(where: { $0.model() === branch.model() }) else {
                reasons.insert(.branchIdentity)
                continue
            }
            for (offset, sibling) in siblings.enumerated() where offset != position {
                guard (sibling !== sibling.model()) == presentation else {
                    reasons.insert(.siblingIdentity)
                    rejectedSibling(sibling, nil)
                    continue
                }
                guard sibling.zPosition.isFinite else {
                    reasons.insert(.siblingGeometry)
                    rejectedSibling(sibling, nil)
                    continue
                }
                let inFront = sibling.zPosition > branch.zPosition ||
                    (sibling.zPosition == branch.zPosition && offset > position)
                if inFront {
                    foreground(
                        sibling, over: converted, in: parent, presentation: presentation,
                        allReasons: &reasons, rejectedSibling: rejectedSibling
                    )
                }
            }
        }
        return reasons
    }

    private static func samePlacement(_ shown: CALayer, _ model: CALayer) -> Bool {
        shown.bounds == model.bounds && shown.position == model.position && shown.anchorPoint == model.anchorPoint
            && shown.isHidden == model.isHidden && shown.opacity == model.opacity && shown.zPosition == model.zPosition
            && shown.masksToBounds == model.masksToBounds
    }

    private static func finite(_ rect: CGRect) -> Bool {
        rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
    }

    private static func hasGeometry(_ layer: CALayer) -> Bool {
        !(layer is CATransformLayer) && finite(layer.bounds) && layer.zPosition.isFinite && (0...1).contains(layer.opacity)
            && layer.position.x.isFinite && layer.position.y.isFinite
            && layer.anchorPoint.x.isFinite && layer.anchorPoint.y.isFinite && layer.anchorPointZ == 0
            && !layer.isGeometryFlipped && layer.cornerRadius.isFinite && layer.cornerRadius >= 0
            && layer.borderWidth.isFinite && layer.borderWidth >= 0
            && CATransform3DIsIdentity(layer.transform) && CATransform3DIsIdentity(layer.sublayerTransform)
    }

    private static func animating(_ layer: CALayer) -> Bool {
        layer.model().animationKeys()?.isEmpty == false
    }

    private static func hasFilters(_ layer: CALayer) -> Bool {
        layer.compositingFilter != nil || layer.filters?.isEmpty == false || layer.backgroundFilters?.isEmpty == false
    }

    private static func insideRoundedBounds(_ region: CGRect, of layer: CALayer, inset: CGFloat) -> Bool {
        let inner = layer.bounds.insetBy(dx: inset, dy: inset)
        if layer.cornerRadius == 0 { return inner.contains(region) }
        let corner = layer.cornerRadius * CALayer.cornerCurveExpansionFactor(layer.cornerCurve)
        return inner.insetBy(dx: corner, dy: 0).contains(region) || inner.insetBy(dx: 0, dy: corner).contains(region)
    }

    private static func borderPaints(_ layer: CALayer, over region: CGRect) -> Bool {
        layer.borderWidth > 0 && layer.borderColor?.alpha != 0 && !layer.bounds.intersection(region).isEmpty
            && !insideRoundedBounds(region, of: layer, inset: layer.borderWidth)
    }

    private static func foreground(
        _ layer: CALayer, over region: CGRect, in parent: CALayer, presentation: Bool,
        allReasons: inout Set<Rejection>, rejectedSibling: SiblingRejection
    ) {
        var reasons = Set<Rejection>()
        var overlap: Bool?
        defer {
            if !reasons.isEmpty {
                allReasons.formUnion(reasons)
                rejectedSibling(layer, overlap)
            }
        }
        guard (layer !== layer.model()) == presentation, type(of: layer) == type(of: layer.model()) else {
            reasons.insert(.siblingIdentity)
            return
        }
        let local = hasGeometry(layer) ? layer.convert(region, from: parent) : .null
        let placed = finite(local)
        if !placed { reasons.insert(.siblingGeometry) }
        let moving = animating(layer)
        if moving { reasons.insert(.siblingAnimation) }
        if layer.isHidden || layer.opacity == 0 { return }

        let clipped = placed ? layer.bounds.intersection(local) : .null
        let overlaps = !clipped.isEmpty
        if placed { overlap = overlaps }
        let filters = hasFilters(layer)
        let shadow = layer.shadowOpacity != 0
        if placed && !moving && !overlaps && layer.masksToBounds && !filters && !layer.shouldRasterize && !shadow { return }
        if filters { reasons.insert(.siblingFilter) }
        if shadow { reasons.insert(.siblingShadow) }
        if layer.shouldRasterize { reasons.insert(.siblingRasterization) }

        let shape = type(of: layer) == CAShapeLayer.self ? layer as? CAShapeLayer : nil
        if type(of: layer) != CALayer.self && shape == nil {
            reasons.insert(overlaps ? .siblingSubclass : .siblingUnboundedSubclass)
        }
        guard placed else { return }
        let boundedContents = layer.contentsGravity == .resize || layer.contentsGravity == .resizeAspect
        if overlaps || !boundedContents {
            if layer.contents != nil { reasons.insert(overlaps ? .siblingContents : .siblingUnboundedContents) }
            if layer.model().needsDisplay() || layer.drawsAsynchronously { reasons.insert(.siblingDisplay) }
        }
        if overlaps && (layer.backgroundColor?.alpha ?? 0) != 0 { reasons.insert(.siblingBackground) }
        if overlaps && borderPaints(layer, over: local) { reasons.insert(.siblingBorder) }

        let childRegion = layer.masksToBounds ? clipped : local
        guard !childRegion.isEmpty else { return }
        if let shape, let path = shape.path, !path.isEmpty {
            let fill = (shape.fillColor?.alpha ?? 0) != 0
            let stroke = (shape.strokeColor?.alpha ?? 0) != 0
            if fill || stroke {
                let width = stroke ? shape.lineWidth * max(1, shape.miterLimit) : 0
                if width.isFinite && width >= 0 {
                    let padding = stroke ? max(1, width) : 0
                    let extent = path.boundingBoxOfPath.insetBy(dx: -padding, dy: -padding)
                    if !finite(extent) {
                        reasons.insert(.siblingShapeGeometry)
                    } else if !extent.intersection(childRegion).isEmpty {
                        reasons.insert(.siblingShape)
                    }
                } else {
                    reasons.insert(.siblingShapeGeometry)
                }
            }
        }
        for child in layer.sublayers ?? [] {
            foreground(
                child, over: childRegion, in: layer, presentation: presentation,
                allReasons: &allReasons, rejectedSibling: rejectedSibling
            )
        }
    }
}

@MainActor
private enum GeneratorReviewRaster {
    enum Comparison: String {
        case equal = "m"
        case different = "d"
        case unavailable = "u"
    }

    static func bitmap(width: Int, height: Int) -> CGContext? {
        guard let color = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: color, bitmapInfo: format
        )
    }

    static func render(_ layer: CALayer, into bitmap: CGContext, origin: CGPoint) {
        bitmap.saveGState()
        bitmap.translateBy(x: origin.x, y: CGFloat(bitmap.height) - origin.y)
        bitmap.scaleBy(x: 3, y: -3)
        layer.render(in: bitmap)
        bitmap.restoreGState()
    }

    static func compare(_ ink: CGRect, reference: CGContext, window: CALayer?) -> Comparison {
        let bounds = CGRect(x: 0, y: 0, width: reference.width, height: reference.height)
        guard let window, !ink.isEmpty, ink == ink.integral, bounds.contains(ink), let expected = reference.data,
              let comparison = bitmap(width: Int(ink.width), height: Int(ink.height)), let actual = comparison.data
        else { return .unavailable }
        defer { withExtendedLifetime((reference, comparison)) {} }
        comparison.clear(CGRect(x: 0, y: 0, width: comparison.width, height: comparison.height))
        render(window, into: comparison, origin: CGPoint(x: -ink.minX, y: -ink.minY))
        let left = Int(ink.minX) * 4
        let top = Int(ink.minY)
        for row in 0..<comparison.height {
            let expectedRow = expected.advanced(by: (top + row) * reference.bytesPerRow + left)
            let actualRow = actual.advanced(by: row * comparison.bytesPerRow)
            if memcmp(expectedRow, actualRow, comparison.width * 4) != 0 { return .different }
        }
        return .equal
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
                  scene.screen.scale == 3, scene.screen.bounds == CGRect(x: 0, y: 0, width: 402, height: 874),
                  window.bounds == scene.screen.bounds, window.layer.bounds == window.bounds,
                  window.convert(window.bounds, to: scene.screen.coordinateSpace) == scene.screen.bounds
            else { return "surface-bounds" }
            guard let region = region(on: surface) else { return "surface-row" }
            let inWindow = surface.convert(region, to: window)
            var rejected = [String]()
            if !window.bounds.inset(by: window.safeAreaInsets).contains(inWindow) || !visible(surface, region: region) {
                rejected.append("surface-visibility")
            }
            let onScreen = window.convert(inWindow, to: scene.screen.coordinateSpace)
            let scale = CGAffineTransform(scaleX: 3, y: 3)
            let native = onScreen.applying(scale)
            let surfaceOrigin = surface.convert(CGPoint.zero, to: window)
            let origin = window.convert(surfaceOrigin, to: scene.screen.coordinateSpace).applying(scale)
            let frame = native.integral
            guard origin.x.isFinite, origin.y.isFinite,
                  !frame.isEmpty, CGRect(x: 30, y: 780, width: 1146, height: 1587).contains(frame),
                  abs(native.width - region.width * 3) < 0.001,
                  abs(native.height - region.height * 3) < 0.001, frame.height <= 204
            else { return "surface-bounds" }
            if !GeneratorLayerOrder.syntheticCasesPass { rejected.append("surface-layer-fixtures") }
            if !unobstructed(surface, in: window, rect: inWindow) { rejected.append("surface-hit") }
            if kind == .stepper {
                let canIncrement = value < stepperRange.upperBound
                let canDecrement = value > stepperRange.lowerBound
                let correctActions = (value == 8 && canIncrement && !canDecrement)
                    || (value == 128 && canDecrement && !canIncrement)
                if stepperRange != 8...128 || !stepperRange.contains(value) || !correctActions {
                    rejected.append("surface-stepper-range")
                }
            }
            let list = nativeList(containing: surface)
            let listFrame = list.flatMap { nativeListFrame($0) }
            if let listFrame {
                if !listFrame.contains(frame) { rejected.append("surface-list-bounds") }
            } else {
                rejected.append("surface-list")
            }

            switch isolatedRaster(surface, origin: origin, native: native) {
            case .failure:
                return rejectionReport(rejected + ["raster"])
            case let .overflow(host, ink):
                if !rejected.isEmpty { return rejectionReport(rejected + ["surface-visual"]) }
                return "ink-overflow:\(coordinates(host)):\(coordinates(ink))"
            case let .pixels(ink, reference):
                let root = window.layer
                let presentation: CALayer? = root.presentation().flatMap { layer in
                    layer !== root && layer.model() === root ? layer : nil
                }
                let modelComparison = GeneratorReviewRaster.compare(ink, reference: reference, window: root)
                let shownComparison = GeneratorReviewRaster.compare(ink, reference: reference, window: presentation)
                let comparisons = modelComparison.rawValue + shownComparison.rawValue
                if modelComparison != .equal || shownComparison != .equal {
                    rejected.append("surface-visual")
                }
                let translatedInk = ink.offsetBy(dx: -origin.x, dy: -origin.y)
                let localInk = translatedInk.applying(CGAffineTransform(scaleX: 1.0 / 3, y: 1.0 / 3))
                let model = list.map {
                    GeneratorLayerOrder.audit(localInk, from: surface.layer, through: root, within: $0.layer, in: root)
                }
                let shown = list.map {
                    GeneratorLayerOrder.audit(localInk, from: surface.layer, through: root, within: $0.layer, in: presentation)
                }
                guard rejected.isEmpty, model?.reasons.isEmpty == true, shown?.reasons.isEmpty == true, let listFrame else {
                    return rejectionReport(rejected, model: model, presentation: shown, comparisons: comparisons)
                }
                guard let data = encodeIsolatedRaster(reference, frame: frame) else {
                    return rejectionReport(["raster"], comparisons: comparisons)
                }
                let prefix = "isolated-v2:\(binding):\(value):\(kind.rawValue):\(coordinates(frame)):"
                let digest = hexDigest(Data(prefix.utf8) + data)
                let visual = "\(coordinates(ink)):\(coordinates(listFrame))"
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

        private func rejectionReport(
            _ codes: [String], model: GeneratorLayerOrder.Audit? = nil, presentation: GeneratorLayerOrder.Audit? = nil,
            comparisons: String = "uu"
        ) -> String {
            let modelCodes = model?.reasons.map(\.rawValue).sorted().joined() ?? ""
            let presentationCodes = presentation?.reasons.map(\.rawValue).sorted().joined() ?? ""
            let modelSites = model?.sites.sorted().joined(separator: ",") ?? ""
            let presentationSites = presentation?.sites.sorted().joined(separator: ",") ?? ""
            return "surface-reject:\(codes.joined(separator: ",")):\(modelCodes):\(presentationCodes):\(comparisons):\(modelSites):\(presentationSites)"
        }

        private func nativeList(containing surface: UIView) -> UIView? {
            var ancestor = surface.superview
            while let view = ancestor {
                if view is UICollectionView || view is UITableView { return view }
                ancestor = view.superview
            }
            return nil
        }

        private func nativeListFrame(_ list: UIView) -> CGRect? {
            let screen = UIAccessibility.convertToScreenCoordinates(list.bounds, in: list)
            let native = screen.applying(CGAffineTransform(scaleX: 3, y: 3)).integral
            let clipped = native.intersection(CGRect(x: 0, y: 0, width: 1206, height: 2622))
            return clipped.isEmpty ? nil : clipped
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
            case pixels(CGRect, CGContext)
        }

        private func isolatedRaster(_ surface: UIView, origin: CGPoint, native: CGRect) -> Raster {
            let width = 1206
            let height = 2622
            guard let background = surface.backgroundColor?.resolvedColor(with: surface.traitCollection),
                  let bitmap = GeneratorReviewRaster.bitmap(width: width, height: height), let bytes = bitmap.data
            else { return .failure }
            bitmap.setFillColor(background.cgColor)
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let pixels = bytes.assumingMemoryBound(to: UInt32.self)
            let blank = pixels[0]
            GeneratorReviewRaster.render(surface.layer, into: bitmap, origin: origin)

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
            return .pixels(ink, bitmap)
        }

        private func encodeIsolatedRaster(_ bitmap: CGContext, frame: CGRect) -> Data? {
            guard let bytes = bitmap.data else { return nil }
            defer { withExtendedLifetime(bitmap) {} }
            let pixels = bytes.assumingMemoryBound(to: UInt32.self)
            let stride = bitmap.bytesPerRow / 4
            var rgba = Data()
            rgba.reserveCapacity(Int(frame.width * frame.height) * 4)
            let rowWidth = Int(frame.width)
            for y in Int(frame.minY)..<Int(frame.maxY) {
                let row = pixels + y * stride + Int(frame.minX)
                let alphaMask = UInt32(bigEndian: 0xff)
                guard (0..<rowWidth).allSatisfy({ row[$0] & alphaMask == alphaMask }) else { return nil }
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
            guard byteCount > 0 else { return nil }
            return compressed.prefix(byteCount)
        }
    }
}
#endif
