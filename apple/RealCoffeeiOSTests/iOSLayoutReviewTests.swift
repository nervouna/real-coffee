#if DEBUG && IOS_LAYOUT_REVIEW && targetEnvironment(simulator)
import CoreML
import CryptoKit
import ImageIO
import SwiftUI
import Vision
import XCTest
@testable import RealCoffeeKit
@testable import RealCoffeeiOS

final class iOSLayoutReviewTests: XCTestCase {
    @MainActor
    func testSyntheticLayouts() async throws {
        try verifyRun()
        checkpoint("destination")
        let destination = try await LayoutDestination()
        try verifySplitGeometry()
        var images: [String: Data] = [:]
        for style in [UIUserInterfaceStyle.light, .dark] {
            try verifyRun()
            checkpoint("fixture")
            let fixture = try LayoutFixture(destination: destination, style: style)
            do {
                try await fixture.collect()
            } catch {
                if let issue = error as? VaultIssue { XCTFail("Layout stage: \(issue.rawValue)") }
                fixture.reportPosition()
                await fixture.close()
                throw CancellationError()
            }
            await fixture.close()
            for (name, image) in fixture.images {
                try expectLayout(images[name] == nil)
                images[name] = image
            }
        }
        try verifyRun()
        checkpoint("attachments")
        var digest = SHA256()
        digest.update(data: Data((destination.context + "\n").utf8))
        for name in images.keys.sorted() {
            let data = try XCTUnwrap(images[name])
            digest.update(data: Data((name + "\n").utf8))
            digest.update(data: Data(SHA256.hash(data: data)))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let receipt = digest.finalize().map { String(format: "%02x", $0) }.joined()
        checkpoint("receipt")
        XCTContext.runActivity(named: "Synthetic layouts \(receipt)") { _ in }
    }

    @MainActor
    private func verifyRun() throws {
        let run = try XCTUnwrap(testRun, "Layout stage: test")
        try expectLayout(run.test === self, stage: "test")
        try expectLayout(run.startDate != nil && run.stopDate == nil, stage: "test")
        try expectLayout(run.totalFailureCount == 0 && !run.hasBeenSkipped, stage: "test")
    }
}

private func checkpoint(_ step: StaticString, at position: String = "run") {
    FileHandle.standardError.write(Data("Layout checkpoint: \(position) \(step)\n".utf8))
}

private func expectLayout(
    _ condition: Bool, stage: StaticString = "state", file: StaticString = #filePath, line: UInt = #line
) throws {
    guard condition else {
        XCTFail("Layout stage: \(stage)", file: file, line: line)
        throw CancellationError()
    }
}

private enum VaultIssue: String, Error {
    case hierarchy, responders, accessibility, crop, compute
    case transition, selection, list, overlap, inset, unstable
    case transformedHeight, viewportWidth, viewportHeight, clippedWidth, clippedHeight
    case split, collapsed, column, scroll, frameWidth, frameHeight, rawHeight
    case missingBody, bodyWidth, bodyHeight, visibleHeight, visibleWidth, extentMismatch
    case headingMissing, headingMismatch, headingClipped, ambiguous
    case titleRegion, recognition, emptyReading, ambiguousReading, incorrectReading
}

private enum DetailObservation: String {
    case backing, bodySafe, bodyMargins, columnMargins, underlay, aligned, unaligned
    case header, navigation, noTitle, pendingReading, readTitle
}

private struct DetailGeometry {
    let frame: CGRect
    let safe: CGRect
    let adjusted: CGRect
    let content: CGRect

    var viewport: CGRect { frame.intersection(safe).intersection(adjusted) }
    var visible: CGRect { content.intersection(viewport) }

    func issue(beside list: CGRect) -> VaultIssue? {
        guard frame.height > 400 else { return .frameHeight }
        guard frame.width > 320 else { return .frameWidth }
        guard content.height > 120 else { return .bodyHeight }
        guard content.width > 320 else { return .bodyWidth }
        guard viewport.height > 400 else { return .viewportHeight }
        guard viewport.width > 320 else { return .viewportWidth }
        guard visible.height > 120 else { return .visibleHeight }
        guard visible.width > 320 else { return .visibleWidth }
        guard list.minX < 100, list.width >= 300, list.height > 400 else { return .list }
        guard safe.minX >= 300, viewport.minX >= 300, list.maxX <= viewport.minX else { return .overlap }
        guard max(content.minX, adjusted.minX) >= list.maxX else { return .inset }
        return nil
    }
}

private struct MountedDetail {
    let geometry: DetailGeometry
    let list: CGRect
    let visible: CGRect
    let bodySafe: CGRect
    let margins: CGRect
    let columnMargins: CGRect
    let aligned: Bool

    func separated(_ guide: CGRect) -> Bool {
        guard geometry.content.contains(guide), guide.minX >= 300, guide.minX >= list.maxX else { return false }
        let area = visible.intersection(guide)
        return area.width > 320 && area.height > 120
    }

    var visibleIssue: VaultIssue? {
        if let original = geometry.issue(beside: list), original != .inset { return original }
        guard visible.height > 120 else { return .clippedHeight }
        guard visible.width > 320 else { return .clippedWidth }
        return nil
    }

    var guided: Bool { separated(bodySafe) || separated(margins) }

    var columnIsSeparated: Bool {
        guard columnMargins.minX >= 300, columnMargins.minX >= list.maxX else { return false }
        let area = columnMargins.intersection(visible)
        return area.width > 320 && area.height > 120
    }

    func issue(heading: CGRect?, navigation: Bool = false) -> VaultIssue? {
        if let visibleIssue { return visibleIssue }
        if let heading {
            guard !heading.isEmpty, visible.contains(heading), heading.minY < visible.minY + 120,
                  heading.minX >= 300, heading.minX >= list.maxX else { return .headingClipped }
        } else if !aligned {
            return .extentMismatch
        }
        if geometry.issue(beside: list) == .inset {
            let namedColumn = navigation && columnIsSeparated
            guard guided || (aligned && (heading != nil || namedColumn)) else { return .inset }
        }
        guard heading != nil || navigation else { return .headingMissing }
        return nil
    }

    var titleArea: CGRect {
        let region = CGRect(
            x: geometry.viewport.minX + 68, y: visible.minY,
            width: geometry.viewport.width - 76, height: 92
        )
        return visible.intersection(region)
    }
}

private enum DetailProof {
    case verified(FfiVaultItem)
    case pending(FfiVaultItem, MountedDetail)
}

private func headingEvidence(
    expected: String, titles: Set<String>, header: String?, aligned: Bool
) -> VaultIssue? {
    if !titles.isEmpty && titles != [expected] { return .headingMismatch }
    if let header { return header == expected ? nil : .headingMismatch }
    guard titles.contains(expected) else { return .headingMissing }
    return aligned ? nil : .extentMismatch
}

private func visionRegion(_ area: CGRect, in image: CGRect) -> CGRect {
    CGRect(
        x: (area.minX - image.minX) / image.width, y: (image.maxY - area.maxY) / image.height,
        width: area.width / image.width, height: area.height / image.height
    )
}

private func renderedFrame(_ box: CGRect, in image: CGRect) -> CGRect {
    CGRect(
        x: image.minX + box.minX * image.width, y: image.maxY - box.maxY * image.height,
        width: image.width * box.width, height: image.height * box.height
    )
}

private func titlePixels(_ area: CGRect, in image: CGRect, scale: CGFloat) -> CGRect {
    let pixels = CGRect(x: 0, y: 0, width: image.width * scale, height: image.height * scale)
    let region = renderedFrame(visionRegion(area, in: image), in: pixels)
    let x = region.minX.rounded(.up)
    let y = region.minY.rounded(.up)
    return CGRect(x: x, y: y, width: region.maxX.rounded(.down) - x, height: region.maxY.rounded(.down) - y)
}

private struct TitleLine {
    let text: String
    let rect: CGRect
}

private func exactTitle(_ lines: [TitleLine], expected: String, in area: CGRect) -> Result<CGRect, VaultIssue> {
    guard !lines.isEmpty else { return .failure(.emptyReading) }
    guard lines.count <= 2 else { return .failure(.ambiguousReading) }
    let ordered = lines.sorted { $0.rect.minY < $1.rect.minY }
    var bounds = CGRect.null
    var parts: [String] = []
    for line in ordered {
        guard !line.rect.isEmpty, area.contains(line.rect) else { return .failure(.headingClipped) }
        guard !line.text.isEmpty, !bounds.intersects(line.rect) else { return .failure(.ambiguousReading) }
        bounds = bounds.union(line.rect)
        parts.append(line.text)
    }
    guard parts.joined(separator: " ") == expected else { return .failure(.incorrectReading) }
    return .success(bounds)
}

@concurrent
private func readTitle(
    _ png: Data, in image: CGRect, area: CGRect, scale: CGFloat, expected: String, position: String
) async throws -> CGRect {
    try Task.checkCancellation()
    return try autoreleasepool {
        checkpoint("crop", at: position)
        let pixels = titlePixels(area, in: image, scale: scale)
        let bounds = CGRect(
            x: image.minX + pixels.minX / scale, y: image.minY + pixels.minY / scale,
            width: pixels.width / scale, height: pixels.height / scale
        )
        guard area.contains(bounds), !bounds.isEmpty,
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let full = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGFloat(full.width) == image.width * scale, CGFloat(full.height) == image.height * scale,
              let crop = full.cropping(to: pixels),
              CGFloat(crop.width) == pixels.width, CGFloat(crop.height) == pixels.height else { throw VaultIssue.crop }
        checkpoint("compute", at: position)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        request.recognitionLevel = .accurate
        request.minimumTextHeight = 0.01 * Float(image.height / bounds.height)
        do {
            for (stage, devices) in try request.supportedComputeStageDevices {
                for case .cpu(let cpu) in devices {
                    request.setComputeDevice(.cpu(cpu), for: stage)
                    break
                }
            }
        } catch {
            throw VaultIssue.compute
        }
        checkpoint("recognize", at: position)
        do {
            try VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])
        } catch {
            throw VaultIssue.recognition
        }
        checkpoint("reading", at: position)
        var lines: [TitleLine] = []
        for observation in request.results ?? [] {
            let rect = renderedFrame(observation.boundingBox, in: bounds)
            guard rect.height >= 16 else { continue }
            let choices = observation.topCandidates(2)
            guard let first = choices.first, first.confidence >= 0.5,
                  choices.dropFirst().allSatisfy({ $0.confidence < first.confidence }) else {
                throw VaultIssue.ambiguousReading
            }
            lines.append(TitleLine(text: first.string, rect: rect))
        }
        return try exactTitle(lines, expected: expected, in: bounds).get()
    }
}

private func verifySplitGeometry() throws {
    let sidebar = CGRect(x: 0, y: 80, width: 384, height: 1200)
    let pane = CGRect(x: 384, y: 80, width: 648, height: 1200)
    let full = sidebar.union(pane)
    let body = CGRect(x: 384, y: 80, width: 648, height: 240)
    let tiled = DetailGeometry(frame: pane, safe: pane, adjusted: pane, content: body)
    let extended = DetailGeometry(frame: full, safe: pane, adjusted: pane, content: body)
    let background = DetailGeometry(frame: full, safe: pane, adjusted: full, content: full)
    let covered = DetailGeometry(frame: full, safe: full, adjusted: pane, content: body)
    let narrow = DetailGeometry(frame: full, safe: pane.insetBy(dx: 164, dy: 0), adjusted: pane, content: body)
    let short = DetailGeometry(frame: full, safe: pane, adjusted: pane, content: body.insetBy(dx: 0, dy: 60))
    let offscreen = DetailGeometry(frame: full, safe: pane, adjusted: pane, content: body.offsetBy(dx: 0, dy: 1200))
    try expectLayout(tiled.issue(beside: sidebar) == nil && extended.issue(beside: sidebar) == nil)
    try expectLayout(extended.issue(beside: .null) == .list)
    try expectLayout(extended.issue(beside: sidebar.offsetBy(dx: 10, dy: 0)) == .overlap)
    try expectLayout(background.issue(beside: sidebar) == .inset && covered.issue(beside: sidebar) == .overlap)
    try expectLayout(narrow.issue(beside: sidebar) == .viewportWidth && short.issue(beside: sidebar) == .bodyHeight)
    try expectLayout(offscreen.issue(beside: sidebar) == .visibleHeight)
    let misplaced = DetailGeometry(frame: full, safe: pane, adjusted: pane, content: body.offsetBy(dx: -384, dy: 0))
    let clipped = DetailGeometry(frame: full, safe: pane, adjusted: pane, content: body.offsetBy(dx: 0, dy: -120))
    let thin = DetailGeometry(frame: full, safe: pane, adjusted: pane, content: body.insetBy(dx: 164, dy: 0))
    try expectLayout(misplaced.issue(beside: sidebar) == .visibleWidth)
    try expectLayout(clipped.issue(beside: sidebar) == .visibleHeight)
    try expectLayout(thin.issue(beside: sidebar) == .bodyWidth)
    let underlay = DetailGeometry(frame: full, safe: pane, adjusted: full, content: full)
    let title = CGRect(x: 464, y: 96, width: 180, height: 32)
    func mounted(_ safe: CGRect, _ margins: CGRect, column: CGRect = .null, aligned: Bool = true) -> MountedDetail {
        MountedDetail(
            geometry: underlay, list: sidebar, visible: body, bodySafe: safe, margins: margins,
            columnMargins: column, aligned: aligned
        )
    }
    try expectLayout(mounted(pane, full).issue(heading: nil, navigation: true) == nil)
    try expectLayout(mounted(full, pane.insetBy(dx: 8, dy: 8)).issue(heading: nil, navigation: true) == nil)
    try expectLayout(mounted(pane, full).issue(heading: nil) == .headingMissing)
    try expectLayout(mounted(full, full).issue(heading: title) == nil)
    try expectLayout(mounted(full, full).issue(heading: nil) == .inset)
    try expectLayout(mounted(full, full, column: pane).issue(heading: nil, navigation: true) == nil)
    try expectLayout(mounted(full, full, column: pane).issue(heading: nil) == .inset)
    try expectLayout(mounted(full, full, column: full).issue(heading: nil, navigation: true) == .inset)
    let unrelated = mounted(full, full, column: pane, aligned: false)
    try expectLayout(unrelated.issue(heading: nil, navigation: true) == .extentMismatch)
    try expectLayout(mounted(full, full, aligned: false).issue(heading: title) == .inset)
    try expectLayout(mounted(pane, full, aligned: false).issue(heading: nil) == .extentMismatch)
    try expectLayout(mounted(pane, full).issue(heading: title.offsetBy(dx: -120, dy: 0)) == .headingClipped)
    try expectLayout(mounted(full, pane.insetBy(dx: 164, dy: 0)).issue(heading: nil) == .inset)
    try expectLayout(headingEvidence(expected: "A", titles: ["A"], header: nil, aligned: true) == nil)
    try expectLayout(headingEvidence(expected: "A", titles: [], header: "A", aligned: false) == nil)
    try expectLayout(headingEvidence(expected: "A", titles: [], header: nil, aligned: true) == .headingMissing)
    try expectLayout(headingEvidence(expected: "A", titles: ["A"], header: "B", aligned: true) == .headingMismatch)
    try expectLayout(headingEvidence(expected: "A", titles: ["B"], header: "A", aligned: true) == .headingMismatch)
    try expectLayout(headingEvidence(expected: "A", titles: ["A"], header: nil, aligned: false) == .extentMismatch)
    let image = CGRect(x: 0, y: 32, width: 1024, height: 1024)
    let region = CGRect(x: 512, y: 96, width: 448, height: 64)
    let normalized = CGRect(x: 0.5, y: 0.875, width: 0.4375, height: 0.0625)
    try expectLayout(visionRegion(region, in: image) == normalized)
    try expectLayout(renderedFrame(normalized, in: image) == region)
    let pixels = CGRect(x: 1024, y: 128, width: 896, height: 128)
    try expectLayout(titlePixels(region, in: image, scale: 2) == pixels)
    let fractional = region.insetBy(dx: 0.25, dy: 0.25)
    try expectLayout(titlePixels(fractional, in: image, scale: 2) == pixels.insetBy(dx: 1, dy: 1))
    let first = TitleLine(text: "First", rect: title)
    let second = TitleLine(text: "Second", rect: title.offsetBy(dx: 0, dy: 36))
    let outside = TitleLine(text: "First", rect: title.offsetBy(dx: -100, dy: 0))
    try expectLayout(exactTitle([first], expected: "First", in: body) == .success(title))
    let wrapped = exactTitle([second, first], expected: "First Second", in: body)
    try expectLayout(wrapped == .success(first.rect.union(second.rect)))
    try expectLayout(exactTitle([], expected: "First", in: body) == .failure(.emptyReading))
    try expectLayout(exactTitle([first], expected: "Second", in: body) == .failure(.incorrectReading))
    try expectLayout(exactTitle([first, first], expected: "First", in: body) == .failure(.ambiguousReading))
    try expectLayout(exactTitle([outside], expected: "First", in: body) == .failure(.headingClipped))
}

@MainActor
private struct LayoutDestination {
    let context: String
    let scene: UIWindowScene
    let phone: Bool
    var form: String { phone ? "iphone" : "ipad" }
    var scale: CGFloat { phone ? 3 : 2 }
    var size: CGSize { phone ? CGSize(width: 402, height: 874) : CGSize(width: 1032, height: 1376) }

    init() async throws {
        try expectLayout(!iOSUITestFixture.isActive, stage: "fixture")
        try expectLayout(UIApplication.shared.delegate is LayoutReviewHost, stage: "host")
        try expectLayout(Bundle.main.bundleIdentifier == "io.damao.realcoffee.layout", stage: "host")
        try expectLayout(Bundle.main.bundleURL.lastPathComponent == "LayoutReviewHost.app", stage: "host")
        let bundle = Bundle(for: iOSLayoutReviewTests.self)
        try expectLayout(bundle.bundleIdentifier == "io.damao.realcoffee.layout.tests", stage: "bundle")
        try expectLayout(bundle.bundleURL.lastPathComponent == "LayoutReviewTests.xctest", stage: "bundle")

        let env = ProcessInfo.processInfo.environment
        context = env["RC_LAYOUT_CONTEXT"] ?? ""
        let parts = context.components(separatedBy: "/")
        try expectLayout(parts.count == 12, stage: "context")
        let prefix = ["ios-layout-review", "733-ios-layout-review", "main"]
        try expectLayout(parts.prefix(3).elementsEqual(prefix), stage: "context")
        for index in [3, 4, 5, 8] {
            let hash = parts[index]
            let hexadecimal = hash.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
            try expectLayout(hash.count == 40 && hexadecimal, stage: "context")
        }
        for index in [6, 7] {
            let number = parts[index]
            try expectLayout((UInt64(number) ?? 0) > 0 && number.first != "0", stage: "context")
            try expectLayout(number.allSatisfy { $0.isASCII && $0.isNumber }, stage: "context")
        }
        let stamp = SHA256.hash(data: Data(context.utf8)).map { String(format: "%02x", $0) }.joined()
        let expectedStamp = Bundle.main.object(forInfoDictionaryKey: "RCLayoutContextSHA256") as? String
        try expectLayout(stamp == expectedStamp, stage: "session")
        let device = try XCTUnwrap(UUID(uuidString: parts[10]), "Layout stage: destination")
        let session = try XCTUnwrap(UUID(uuidString: parts[11]), "Layout stage: session")
        try expectLayout(session != device && session.uuidString.lowercased() == parts[11], stage: "session")
        try expectLayout(session.uuid.6 >> 4 == 4 && session.uuid.8 >> 6 == 2, stage: "session")
        try expectLayout(env["SIMULATOR_UDID"]?.lowercased() == parts[10].lowercased(), stage: "destination")
        try expectLayout(UIDevice.current.systemVersion == "26.5", stage: "destination")
        let idiom = UIDevice.current.userInterfaceIdiom
        try expectLayout(idiom == .phone || idiom == .pad, stage: "destination")
        phone = idiom == .phone
        let model = phone ? "iPhone 17" : "iPad Pro 13-inch (M5)"
        try expectLayout(env["SIMULATOR_DEVICE_NAME"] == model, stage: "destination")
        for _ in 0..<50 {
            let scenes = UIApplication.shared.connectedScenes
            try expectLayout(scenes.count <= 1, stage: "scene")
            if let candidate = scenes.first as? UIWindowScene,
               candidate.activationState == .foregroundActive, candidate.keyWindow != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let scenes = UIApplication.shared.connectedScenes
        try expectLayout(scenes.count == 1, stage: "scene")
        scene = try XCTUnwrap(scenes.first as? UIWindowScene, "Layout stage: scene")
        try expectLayout(parts[9] == form, stage: "destination")
        try expectLayout(scene.session.role == .windowApplication, stage: "scene")
        try expectLayout(scene.activationState == .foregroundActive, stage: "scene")
        let host = try XCTUnwrap(scene.delegate as? LayoutReviewScene, "Layout stage: scene")
        try expectLayout(host.window?.windowScene === scene && host.window === scene.keyWindow, stage: "scene")
        try expectLayout(scene.screen.bounds.size == size && scene.screen.scale == scale, stage: "scene")
        try expectLayout(host.window?.bounds.size == size, stage: "scene")
        try expectLayout(scene.effectiveGeometry.interfaceOrientation == .portrait, stage: "scene")
    }
}

@MainActor
private final class LayoutFixture {
    let destination: LayoutDestination
    let style: UIUserInterfaceStyle
    let window: UIWindow
    let defaults: UserDefaults
    let suite: String
    let directory: URL
    let board: UIPasteboard
    let backend = iOSTestKeychainBackend()
    let engine = iOSTestVaultEngine()
    let store: VaultStore
    let banner = ClipboardBannerController()
    let auth = AuthViewModel()
    let items = LayoutFixture.examples()
    private(set) var images: [String: Data] = [:]
    private var detailProof: DetailProof?
    private var observations = Set<DetailObservation>()
    private var position = "run"

    init(destination: LayoutDestination, style: UIUserInterfaceStyle) throws {
        self.destination = destination
        self.style = style
        window = UIWindow(windowScene: destination.scene)
        window.overrideUserInterfaceStyle = style
        window.isUserInteractionEnabled = false
        let domain = "io.damao.realcoffee.layout.\(UUID().uuidString)"
        suite = domain
        defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        try expectLayout(defaults !== UserDefaults.standard, stage: "fixture")
        try expectLayout(defaults.persistentDomain(forName: domain)?.isEmpty != false, stage: "fixture")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        board = UIPasteboard.withUniqueName()
        engine.expectedMasterPassword = ""
        engine.storedUserKey = Data()
        auth.serverUrl = ""
        store = VaultStore(
            environment: AppEnvironment(
                keychainService: suite, storagePaths: StoragePaths(baseDirectory: directory, source: .custom)
            ),
            keychainStore: KeychainStore(service: suite, accessGroup: nil, backend: backend),
            biometricAuthenticator: iOSTestBiometricAuthenticator(available: false),
            clipboardService: ClipboardService(pasteboard: board),
            userDefaults: defaults, engine: engine,
            engineFactory: { _, _, _, _ in throw CancellationError() },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: iOSTestCredentialIdentityStoreClient())
        )
        store.showWebsiteIcons = false
        store.websiteIcons = WebsiteIconLoader(directory: directory.appendingPathComponent("Icons"), now: { .now }) { _ in
            XCTFail("Unexpected website icon request")
            return nil
        }
    }

    private func begin(_ phase: StaticString, variant: String = "none") {
        let appearance = style == .light ? "light" : "dark"
        position = "\(appearance) \(phase) \(variant)"
        observations.removeAll()
        checkpoint("present", at: position)
    }

    func reportPosition() {
        for evidence in observations.map(\.rawValue).sorted() {
            XCTFail("Layout evidence: \(evidence)")
        }
        XCTFail("Layout position: \(position)")
    }

    private func kind(of item: FfiVaultItem) throws -> String {
        switch item.cipherType {
        case .login: return item.isApiCredential ? "api" : "login"
        case .card: return "card"
        case .identity: return "identity"
        case .secureNote: return "note"
        case .sshKey: return "ssh"
        case .other: throw CancellationError()
        }
    }

    func close() async {
        checkpoint("teardown", at: position)
        window.isHidden = true
        window.rootViewController = nil
        if !destination.phone {
            let host = destination.scene.delegate as? LayoutReviewScene
            host?.window?.makeKey()
            if host?.window?.isKeyWindow != true { XCTFail("Layout stage: scene") }
        }
        if store.status == .unlocked {
            do {
                try await store.lock()
            } catch {
                XCTFail("Synthetic vault did not lock")
            }
            await store.settleBiometricKeyOperations()
        }
        UIPasteboard.remove(withName: board.name)
        defaults.removePersistentDomain(forName: suite)
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            XCTFail("Layout stage: fixture")
        }
    }

    private static func examples() -> [FfiVaultItem] {
        let login = iOSTestFixtures.login(
            id: "login", name: "Mountain field journal and summer workshop",
            username: nil, password: nil, uri: "https://journal.invalid"
        )
        let api = iOSTestFixtures.login(
            id: "api", name: "Weather service", username: nil, password: nil,
            uri: "https://weather.invalid", isApiCredential: true
        )
        let note = iOSTestFixtures.secureNote(
            id: "note", name: "Sketchbook", notes: "A short layout example.",
            fields: [FfiVaultField(name: "Example", fieldType: .hidden, value: "••••••••", linkedId: nil)]
        )
        func blank(_ type: FfiCipherType, _ id: String, _ name: String) -> FfiVaultItem {
            FfiVaultItem(
                id: id, organizationId: nil, folderId: nil, cipherType: type, name: name, notes: nil,
                favorite: false, reprompt: nil, fields: [], login: nil, secureNote: nil, card: nil,
                identity: nil, sshKey: nil, passwordHistory: [], collectionIds: [],
                revisionDate: nil, creationDate: nil, deletedDate: nil
            )
        }
        var card = blank(.card, "card", "Travel card")
        card.card = FfiVaultCard(
            cardholderName: "Example", brand: "Visa", number: nil, expMonth: nil, expYear: nil, code: nil
        )
        var identity = blank(.identity, "identity", "Studio")
        identity.identity = FfiVaultIdentity(
            title: nil, firstName: "Sample", middleName: nil, lastName: "Identity", address1: nil, address2: nil,
            address3: nil, city: nil, state: nil, postalCode: nil, country: nil, company: "Example Studio",
            email: nil, phone: nil, ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil
        )
        var ssh = blank(.sshKey, "ssh", "Lab terminal")
        ssh.sshKey = FfiVaultSshKey(publicKey: nil, keyFingerprint: nil)
        return [login, api, note, card, identity, ssh].map { example in
            var item = example
            item.creationDate = "2026-02-01T12:00:00Z"
            item.revisionDate = "2026-03-01T12:00:00Z"
            return item
        }
    }

    func collect() async throws {
        begin("startup")
        try expectLayout(store.status == .signedOut)
        let startup = try await mount(iOSStartupFailureView(message: "Setup unavailable."))
        try await record("startup", root: startup)
        begin("privacy")
        let privacy = try await mount(PrivacyCoverView())
        try await record("privacy", root: privacy)
        begin("sign-in")
        let signIn = try await mount(iOSSignInView(store: store, authViewModel: auth, userDefaults: defaults))
        try await record("sign-in", root: signIn, title: "Sign In")
        begin("two-step")
        auth.twoFactorChallenge = FfiTwoFactorChallenge(
            providers: [.authenticator, .email], providerDataJson: "{}", error: "", errorDescription: ""
        )
        auth.isTwoFactorSheetPresented = true
        try await settlePresentation()
        try await record("two-step", root: signIn, title: "Two-Step")
        begin("close-two-step")
        auth.cancelTwoFactor()
        try await settlePresentation()
        try expectLayout(signIn.presentedViewController == nil)
        window.rootViewController = nil

        begin("lock")
        let lifecycle = iOSAppLifecycleCoordinator(store: store, userDefaults: defaults)
        engine.currentStatus = .locked
        try await store.bootstrap()
        try expectLayout(store.status == .locked && !store.canUnlockWithBiometrics)
        let lock = try await mount(iOSLockView(store: store, authViewModel: auth, lifecycleCoordinator: lifecycle))
        try await record("lock", root: lock, title: "Locked")
        window.rootViewController = nil

        begin("vault")
        engine.storedItems = items
        engine.storedLastSyncAtMs = 1_765_000_000_000
        engine.currentStatus = .unlocked
        try await store.bootstrap()
        try expectLayout(store.status == .unlocked && store.items.count == items.count)
        try await vault(lifecycle: lifecycle)
        begin("watchtower")
        let watchtower = try await mount(iOSWatchtowerView(
            store: store, splitViewModel: VaultSplitViewModel(userDefaults: defaults), clipboardBanner: banner
        ))
        let summary = try form(in: watchtower)
        try expectLayout(rowCounts(in: summary) == [1, 1, 1, 1, 1, 1])
        try expectLayout(visibleRowCounts(in: summary).first == 1)
        let overview = try XCTUnwrap(summary.visibleCells.min { $0.frame.minY < $1.frame.minY })
        try expectLayout(overview.frame.height > 88 && overview.frame.height < 6 * 44)
        try await record("watchtower", root: watchtower, title: "Watchtower")
        for state in ["checking", "enabled", "disabled", "unavailable"] {
            begin("settings", variant: state)
            try await settings(state: state, lifecycle: lifecycle)
        }
        try expectLayout(images.count == (destination.phone ? 25 : 24))
    }

    private func vault(lifecycle: iOSAppLifecycleCoordinator) async throws {
        let model = VaultSplitViewModel(userDefaults: defaults)
        let root = try await mount(
            iOSVaultListView(
                store: store, splitViewModel: model, clipboardBanner: banner,
                lifecycleCoordinator: lifecycle, selectedTab: .constant(.vault)
            ),
            makeKey: !destination.phone
        )
        try await waitForVault(root, model: model)
        let list = try form(in: root)
        try expectLayout(model.filteredItems(in: store).count == items.count && model.openVaultItemId == nil)
        try expectLayout(rowCounts(in: list) == [1, items.count] && list.visibleCells.count >= items.count)
        try expectLayout(visibleRowCounts(in: list) == [1, items.count])
        try expectLayout(destination.phone ? list.bounds.width > 390 : (320...490).contains(list.bounds.width))
        try await record("vault", root: root, title: "Vault")
        for item in items {
            let variant = try kind(of: item)
            begin("detail", variant: variant)
            try expectLayout(variant == item.id)
            model.openVaultItemId = item.id
            try await settlePresentation()
            try await waitForVault(root, model: model, selected: item)
            let access = try XCTUnwrap(iOSDetailAccess(store: store, splitViewModel: model, item: item, showsVaultItem: true))
            try expectLayout(access.canReadFields && access.item?.id == item.id)
            let other = try XCTUnwrap(items.first { $0.id != item.id })
            let unrelated = iOSDetailAccess(store: store, splitViewModel: model, item: other, showsVaultItem: true)
            try expectLayout(unrelated == nil, stage: "selection")
            try await record("detail-" + item.id, root: root)
            if item.cipherType == .secureNote {
                begin("large-type", variant: variant)
                let present = try XCTUnwrap(access.largeTypeAction("field-0"))
                present()
                try await settlePresentation()
                let masked = LargeTypeValue(label: "Example", value: "••••••••")
                try expectLayout(access.canReadFields && model.presentedLargeType(store: store) == masked)
                try await record("large-type", root: root, title: masked.label)
                begin("close-large-type", variant: variant)
                model.dismissLargeType()
                try await settlePresentation()
                try expectLayout(root.presentedViewController == nil)
                try await waitForVault(root, model: model, selected: item)
            }
            begin("close-detail", variant: variant)
            model.closeVaultItem(store: store)
            try await settlePresentation()
            try await waitForVault(root, model: model)
        }

        let editorRows = [
            "login": [5, 3, 2, 2, 1], "api": [4, 5, 2, 1], "note": [5, 2, 2],
            "card": [5, 5, 2, 1], "identity": [5, 6, 9, 3, 2, 1], "ssh": [5, 2, 2, 1],
        ]
        for item in items {
            let variant = try kind(of: item)
            begin("editor", variant: variant)
            try expectLayout(variant == item.id)
            let mode = item.isApiCredential ? ItemEditorMode.createApiCredential : .create(item.cipherType)
            let blankDraft = mode.draft.editFingerprint
            model.presentedEditorMode = mode
            try await settlePresentation()
            try expectLayout(model.openVaultItemId == nil && model.presentedEditorMode?.draft === mode.draft)
            try expectLayout(mode.draft.cipherType == item.cipherType && mode.draft.isApiCredential == item.isApiCredential)
            try expectLayout(mode.draft.state(for: nil, in: store) == .current && !mode.draft.isEditing)
            let editor = try XCTUnwrap(root.presentedViewController)
            let fields = try form(in: editor)
            let rows = try XCTUnwrap(editorRows[item.id])
            try expectLayout(fields.visibleCells.count >= 5 && rowCounts(in: fields) == rows)
            try expectLayout(mode.draft.editFingerprint == blankDraft)
            try expectLayout(mode.draft.name.isEmpty && mode.draft.notes.isEmpty && mode.draft.customFields.isEmpty)
            try expectLayout(mode.draft.loginUsername.isEmpty && mode.draft.loginUris.allSatisfy { $0.uri.isEmpty })
            try expectLayout(mode.draft.loginPassword.isEmpty && mode.draft.loginTotp.isEmpty)
            try expectLayout(mode.draft.sshPrivateKey.isEmpty && mode.draft.expiry == nil)
            try expectLayout(mode.draft.identitySsn.isEmpty && mode.draft.identityPassportNumber.isEmpty)
            try expectLayout(mode.draft.identityLicenseNumber.isEmpty && mode.draft.identityEmail.isEmpty)
            try expectLayout(mode.draft.cardNumber.isEmpty && mode.draft.cardCode.isEmpty && mode.draft.sshMaterial == nil)
            let title = item.isApiCredential ? "New API Credential" : "New Item"
            try await record("editor-" + item.id, root: root, title: title)
            if item.cipherType == .secureNote { try await verifyNoteRows(in: fields) }
            begin("close-editor", variant: variant)
            model.presentedEditorMode = nil
            try await settlePresentation()
            try expectLayout(root.presentedViewController == nil)
            try await waitForVault(root, model: model)
        }
    }

    private func waitForVault(
        _ root: UIHostingController<iOSVaultListView>, model: VaultSplitViewModel, selected: FfiVaultItem? = nil
    ) async throws {
        var pending: Set<VaultIssue> = [.unstable]
        var ready = false
        for _ in 0..<40 {
            checkpoint("sample", at: position)
            window.layoutIfNeeded()
            observations.removeAll()
            detailProof = nil
            let issues = try autoreleasepool {
                try vaultIssues(root, model: model, selected: selected)
            }
            if !issues.isEmpty {
                pending = issues
                ready = false
            } else if ready {
                return
            } else {
                pending = [.unstable]
                ready = true
            }
            try await Task.sleep(for: .milliseconds(75))
        }
        for stage in pending.map(\.rawValue).sorted() {
            XCTFail("Layout stage: \(stage)")
        }
        throw CancellationError()
    }

    private func vaultIssues(
        _ root: UIHostingController<iOSVaultListView>, model: VaultSplitViewModel, selected: FfiVaultItem?
    ) throws -> Set<VaultIssue> {
        guard window.rootViewController === root, let loaded = root.viewIfLoaded, loaded.window === window,
              destination.phone || destination.scene.keyWindow === window,
              root.presentedViewController == nil,
              model.presentedEditorMode == nil, model.presentedLargeType(store: store) == nil
        else { return [.transition] }
        let controllers = try mountedControllers(in: root)
        guard controllers.allSatisfy({ $0.transitionCoordinator == nil }) else { return [.transition] }
        guard root.rootView.store === store, root.rootView.splitViewModel === model,
              model.openVaultItemId == selected?.id, model.selectedItemId == selected?.id,
              model.selectedItem(in: store) == selected
        else { return [.selection] }
        var sidebar: CGRect?
        var detail = loaded
        let views = try visibleViews(in: loaded)
        if selected == nil || !destination.phone {
            let forms = views.compactMap { $0 as? UICollectionView }.filter { $0.bounds.height > 300 }
            guard forms.count == 1, let list = forms.first, !list.isDecelerating,
                  rowCounts(in: list) == [1, items.count], visibleRowCounts(in: list) == [1, items.count]
            else { return [.list] }
            if !destination.phone {
                let visible = try safeFrame(list)
                guard (320...490).contains(list.bounds.width), visible.width >= 300,
                      visible.height > 400, visible.minX < 100 else { return [.list] }
                sidebar = visible
                if let selected, let issue = rowIssue(selected, in: list, visible: visible, model: model) {
                    return [issue]
                }
                let splits = controllers.compactMap { $0 as? UISplitViewController }
                guard let split = splits.first(where: { controller in
                    guard let view = controller.viewIfLoaded else { return false }
                    return list.isDescendant(of: view)
                }) else { return [.split] }
                guard !split.isCollapsed else { return [.collapsed] }
                let column = split.style == .unspecified ? split.viewControllers.last : split.viewController(for: .secondary)
                guard let pane = column?.viewIfLoaded, pane.window === window, !pane.isHidden, pane.alpha > 0,
                      !list.isDescendant(of: pane) else { return [.column] }
                detail = pane
            }
        }
        guard let selected else { return [] }
        guard let access = iOSDetailAccess(store: store, splitViewModel: model, item: selected, showsVaultItem: true),
              access.canReadFields, access.item == selected else { return [.selection] }
        var rejected = Set<VaultIssue>()
        var headings: [TitleLine]?
        var matches = 0
        for case let scroll as UIScrollView in views where !(scroll is UICollectionView) {
            guard scroll.isDescendant(of: detail) else { continue }
            let frame = scroll.convert(scroll.bounds, to: window).intersection(window.bounds)
            guard frame.height > 400 else {
                rejected.insert(.frameHeight)
                continue
            }
            guard frame.width > 320 else {
                rejected.insert(.frameWidth)
                continue
            }
            guard scroll.contentSize.height > 120 else {
                rejected.insert(.rawHeight)
                continue
            }
            let origin = scroll.bounds.origin
            let end = CGPoint(x: origin.x, y: origin.y + scroll.contentSize.height)
            guard scroll.convert(end, to: window).y - scroll.convert(origin, to: window).y > 120 else {
                rejected.insert(.transformedHeight)
                continue
            }
            if let sidebar {
                let issues = try bodyIssues(
                    in: scroll, pane: detail, frame: frame, sidebar: sidebar, item: selected, headings: &headings
                )
                if !issues.isEmpty {
                    rejected.formUnion(issues)
                    continue
                }
            }
            matches += 1
        }
        if matches > 1 { rejected.insert(.ambiguous) }
        if case .pending(_, _)? = detailProof, !observations.isDisjoint(with: [.navigation, .header]) {
            rejected.insert(.ambiguous)
        }
        if matches == 1 && rejected.isDisjoint(with: [.headingMismatch, .headingClipped, .ambiguous]) { return [] }
        return rejected.isEmpty ? [.scroll] : rejected
    }

    private func bodyIssues(
        in scroll: UIScrollView, pane: UIView, frame: CGRect, sidebar: CGRect, item: FfiVaultItem,
        headings: inout [TitleLine]?
    ) throws -> Set<VaultIssue> {
        let safe = try safeFrame(scroll)
        let adjusted = scroll.convert(scroll.bounds.inset(by: scroll.adjustedContentInset), to: window)
        checkpoint("navigation", at: position)
        let titles = try navigationTitles(for: scroll)
        if !titles.isEmpty { observations.insert(.navigation) }
        checkpoint("body", at: position)
        var issues = Set<VaultIssue>()
        var pending: MountedDetail?
        let bodies = try visibleViews(in: scroll, stopAtNestedScroll: true)
        for body in bodies.dropFirst() {
            let bounds = body.convert(body.bounds, to: window)
            let geometry = DetailGeometry(frame: frame, safe: safe, adjusted: adjusted, content: bounds)
            let original = geometry.issue(beside: sidebar)
            if let original, original != .inset {
                issues.insert(original)
                continue
            }
            let mounted = MountedDetail(
                geometry: geometry, list: sidebar, visible: geometry.visible.intersection(try safeFrame(body)),
                bodySafe: body.convert(body.safeAreaLayoutGuide.layoutFrame, to: window),
                margins: body.convert(body.layoutMarginsGuide.layoutFrame, to: window),
                columnMargins: pane.convert(pane.layoutMarginsGuide.layoutFrame, to: window),
                aligned: abs(body.bounds.height - scroll.contentSize.height) <= 1 / destination.scale
            )
            observations.insert(original == .inset ? .underlay : .backing)
            observations.insert(mounted.aligned ? .aligned : .unaligned)
            if mounted.separated(mounted.bodySafe) { observations.insert(.bodySafe) }
            if mounted.separated(mounted.margins) { observations.insert(.bodyMargins) }
            if mounted.columnIsSeparated { observations.insert(.columnMargins) }
            if headings == nil {
                checkpoint("accessibility", at: position)
                headings = try detailHeadings(in: pane)
                checkpoint("body", at: position)
            }
            guard let headings else { throw VaultIssue.accessibility }
            let heading = headings.last?.rect
            let failure = headingIssue(headings, mounted: mounted, item: item, titles: titles)
            if let failure {
                issues.insert(failure)
                if failure == .headingMismatch || failure == .headingClipped || failure == .ambiguous { return issues }
            }
            if let issue = mounted.visibleIssue {
                issues.insert(issue)
                continue
            }
            if let failure {
                if failure == .extentMismatch { continue }
                guard failure == .headingMissing, titles.isEmpty, heading == nil else { return issues }
                observations.insert(.noTitle)
                guard mounted.aligned || mounted.guided else {
                    issues.insert(.extentMismatch)
                    continue
                }
                if let pending, pending.titleArea != mounted.titleArea {
                    issues.insert(.ambiguous)
                    return issues
                }
                pending = mounted
                continue
            }
            if let rejection = mounted.issue(heading: heading, navigation: titles == [item.name]) {
                issues.insert(rejection)
                continue
            }
            detailProof = .verified(item)
            return []
        }
        if let pending {
            observations.insert(.pendingReading)
            detailProof = .pending(item, pending)
            return []
        }
        return issues.isEmpty ? [.missingBody] : issues
    }

    private func navigationTitles(for scroll: UIScrollView) throws -> Set<String> {
        var titles = Set<String>()
        var responder: UIResponder? = scroll
        var visited = Set<ObjectIdentifier>()
        while let current = responder, !(current is UISplitViewController) {
            guard visited.count < 128, visited.insert(ObjectIdentifier(current)).inserted else {
                throw VaultIssue.responders
            }
            if let controller = current as? UIViewController {
                let navigation = (controller as? UINavigationController) ?? controller.navigationController
                let top = navigation?.navigationBar.topItem
                var candidates = [top?.title, (top?.titleView as? UILabel)?.text]
                let stack: [UIViewController?] = [controller, navigation?.visibleViewController, navigation?.topViewController]
                for active in stack {
                    guard let active, let view = active.viewIfLoaded, scroll.isDescendant(of: view) else { continue }
                    candidates.append(active.navigationItem.title)
                    if let title = active.title, items.contains(where: { $0.name == title }) { titles.insert(title) }
                }
                for title in candidates {
                    if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        titles.insert(title)
                    }
                }
            }
            responder = current.next
        }
        return titles
    }

    private func headingIssue(
        _ headings: [TitleLine], mounted: MountedDetail, item: FfiVaultItem, titles: Set<String>
    ) -> VaultIssue? {
        let visible = mounted.visible
        var shared = visible
        for heading in headings {
            let rect = heading.rect
            guard !rect.isEmpty, visible.contains(rect), rect.minY < visible.minY + 120 else { return .headingClipped }
            guard heading.text == item.name else { return .headingMismatch }
            shared = shared.intersection(rect)
            if shared.isEmpty { return .ambiguous }
        }
        return headingEvidence(expected: item.name, titles: titles, header: headings.last?.text, aligned: mounted.aligned)
    }

    private func detailHeadings(in pane: UIView) throws -> [TitleLine] {
        var nodes: [NSObject] = [pane]
        var queued = Set([ObjectIdentifier(pane)])
        func enqueue(_ child: Any?) throws {
            guard let child = child as? NSObject else { throw VaultIssue.accessibility }
            guard queued.insert(ObjectIdentifier(child)).inserted else { return }
            guard nodes.count < 256 else { throw VaultIssue.accessibility }
            nodes.append(child)
        }
        var headings: [TitleLine] = []
        var cursor = 0
        while cursor < nodes.count {
            let node = nodes[cursor]
            cursor += 1
            if let view = node as? UIView {
                guard view.isDescendant(of: pane), view.window === window, !view.isHidden,
                      view.alpha > 0, !view.accessibilityElementsHidden, !(view is UINavigationBar) else { continue }
                for child in view.subviews { try enqueue(child) }
            }
            if let (title, rect) = heading(in: node) {
                observations.insert(.header)
                headings.append(TitleLine(text: title, rect: rect))
            }
            guard !node.isAccessibilityElement else { continue }
            if let children = node.accessibilityElements, !children.isEmpty {
                guard children.count <= 128 else { throw VaultIssue.accessibility }
                for child in children { try enqueue(child) }
            } else if let children = node.automationElements, !children.isEmpty {
                guard children.count <= 128 else { throw VaultIssue.accessibility }
                for child in children { try enqueue(child) }
            } else {
                let count = node.accessibilityElementCount()
                if count == NSNotFound { continue }
                guard (0...128).contains(count) else { throw VaultIssue.accessibility }
                for index in 0..<count { try enqueue(node.accessibilityElement(at: index)) }
            }
        }
        return headings
    }

    private func heading(in node: NSObject) -> (String, CGRect)? {
        if let label = node as? UILabel, let title = label.text,
           label.font.pointSize >= UIFont.preferredFont(forTextStyle: .title1).pointSize,
           items.contains(where: { $0.name == title }) {
            return (title, label.convert(label.bounds, to: window))
        }
        guard node.accessibilityTraits.contains(.header), let title = node.accessibilityLabel,
              items.contains(where: { $0.name == title }) else { return nil }
        return (title, window.convert(node.accessibilityFrame, from: nil as UIWindow?))
    }

    private func checkRenderedTitle(
        _ png: Data, in image: CGRect, expected: String, mounted: MountedDetail
    ) async throws {
        let area = mounted.titleArea
        guard image.contains(area), area.width > 240, area.height == 92,
              area.minX >= 300, area.minX >= mounted.list.maxX else { throw VaultIssue.titleRegion }
        let heading = try await readTitle(
            png, in: image, area: area, scale: destination.scale, expected: expected, position: position
        )
        try Task.checkCancellation()
        observations.insert(.readTitle)
        if let rejection = mounted.issue(heading: heading) { throw rejection }
    }

    private func rowIssue(
        _ item: FfiVaultItem, in list: UICollectionView, visible: CGRect, model: VaultSplitViewModel
    ) -> VaultIssue? {
        let sections = 0..<list.numberOfSections
        guard let row = model.filteredItems(in: store).firstIndex(of: item),
              let section = sections.first(where: { list.numberOfItems(inSection: $0) == items.count })
        else { return .selection }
        let path = IndexPath(item: row, section: section)
        guard let cell = list.cellForItem(at: path),
              visible.intersects(cell.convert(cell.bounds, to: window))
        else { return .list }
        if let paths = list.indexPathsForSelectedItems, !paths.isEmpty, paths != [path] {
            return .selection
        }
        return nil
    }

    private func mountedControllers(in root: UIViewController) throws -> [UIViewController] {
        var stack = [root]
        var mounted: [UIViewController] = []
        while let controller = stack.popLast() {
            guard mounted.count < 256 else { throw VaultIssue.hierarchy }
            mounted.append(controller)
            for child in controller.children where child.viewIfLoaded?.window === window {
                stack.append(child)
            }
        }
        return mounted
    }

    private func safeFrame(_ view: UIView) throws -> CGRect {
        var area = view.convert(view.safeAreaLayoutGuide.layoutFrame, to: window)
        var ancestor = view.superview
        for _ in 0..<128 {
            guard let parent = ancestor else { return area.intersection(window.safeAreaLayoutGuide.layoutFrame) }
            if parent.clipsToBounds || parent.safeAreaInsets.left > 0 || parent.safeAreaInsets.right > 0 {
                area = area.intersection(parent.convert(parent.safeAreaLayoutGuide.layoutFrame, to: window))
            }
            ancestor = parent.superview
        }
        throw VaultIssue.hierarchy
    }

    private func verifyNoteRows(in form: UICollectionView) async throws {
        let section = try XCTUnwrap((0..<form.numberOfSections).last { form.numberOfItems(inSection: $0) > 0 })
        let sourcePath = IndexPath(item: 0, section: section)
        let actionPath = IndexPath(item: 1, section: section)
        form.scrollToItem(at: actionPath, at: .bottom, animated: false)
        try await settlePresentation()
        let source = try XCTUnwrap(form.cellForItem(at: sourcePath))
        let action = try XCTUnwrap(form.cellForItem(at: actionPath))
        let inputs = try visibleViews(in: source).compactMap { $0 as? iOSEnvironmentTextView }
        try expectLayout(inputs.count == 1)
        let input = try XCTUnwrap(inputs.first)
        try expectLayout(input.accessibilityIdentifier == "environmentSource" && input.isEditable && input.text == "")
        try expectLayout(action.isUserInteractionEnabled && !action.isHidden && action.frame.minY >= source.frame.maxY)
        try expectLayout(form.indexPathsForVisibleItems.contains(actionPath) && action.frame.height > 0)
    }

    private func settings(state: String, lifecycle: iOSAppLifecycleCoordinator) async throws {
        let (response, completion) = AsyncStream<Bool>.makeStream()
        defer { completion.finish() }
        let request: @Sendable () async -> Bool = { false }
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: {
                if state == "checking" {
                    for await value in response { return value }
                }
                return state == "enabled"
            },
            requestTurnOn: state == "unavailable" ? nil : request,
            openCredentialSettings: {}
        )
        let root = try await mount(iOSSettingsView(
            store: store, splitViewModel: VaultSplitViewModel(userDefaults: defaults),
            lifecycleCoordinator: lifecycle, clipboardBanner: banner, autoFillHelper: helper
        ))
        try expectLayout(helper.isRefreshing == (state == "checking") && helper.hasCheckedStatus == (state != "checking"))
        try expectLayout(helper.isEnabled == (state == "enabled"))
        let form = try form(in: root)
        let sections = (0..<form.numberOfSections).filter { form.numberOfItems(inSection: $0) > 0 }
        let autoFillRows = state == "disabled" || state == "checking" ? 4 : 3
        try expectLayout(rowCounts(in: form) == [4, 3, 2, 3, autoFillRows, 1])
        let paths = sections.flatMap { section in
            (0..<form.numberOfItems(inSection: section)).map { IndexPath(item: $0, section: section) }
        }
        var covered = Set<IndexPath>()
        @MainActor func visibleRows() -> Set<IndexPath> {
            let visible = form.bounds.inset(by: form.adjustedContentInset).insetBy(dx: -1, dy: -1)
            return Set(paths.filter { path in
                guard let cell = form.cellForItem(at: path) else { return false }
                return visible.contains(cell.frame)
            })
        }
        if destination.phone {
            if state == "disabled" {
                covered = visibleRows()
                try await record("settings-top", root: root, title: "Settings")
            }
            let bottom = form.contentSize.height - form.bounds.height + form.adjustedContentInset.bottom
            form.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            try await settlePresentation()
        } else if let last = paths.last, !visibleRows().contains(last) {
            form.scrollToItem(at: last, at: .bottom, animated: false)
            try await settlePresentation()
        }
        covered.formUnion(visibleRows())
        try expectLayout(Set(paths.suffix(autoFillRows + 1)).isSubset(of: covered))
        if state == "disabled" { try expectLayout(covered == Set(paths)) }
        try await record("settings-" + state, root: root, title: "Settings")
    }

    private func mount<Content: View>(
        _ content: Content, makeKey: Bool = false
    ) async throws -> UIHostingController<Content> {
        let root = UIHostingController(rootView: content)
        window.rootViewController = root
        if makeKey {
            window.makeKeyAndVisible()
        } else {
            window.isHidden = false
        }
        try await settlePresentation()
        return root
    }

    private func settlePresentation() async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        for _ in 0..<25 {
            window.layoutIfNeeded()
            let root = window.rootViewController
            if root?.transitionCoordinator == nil && root?.presentedViewController?.transitionCoordinator == nil {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Layout stage: transition")
        throw CancellationError()
    }

    private func visibleViews(in root: UIView, stopAtNestedScroll: Bool = false) throws -> [UIView] {
        var stack = [root]
        var result: [UIView] = []
        while let view = stack.popLast() {
            guard !view.isHidden, view.alpha > 0, view.window === window else { continue }
            if stopAtNestedScroll && view !== root && view is UIScrollView { continue }
            guard result.count < 4096 else { throw VaultIssue.hierarchy }
            result.append(view)
            stack.append(contentsOf: view.subviews)
        }
        return result
    }

    private func form(in controller: UIViewController) throws -> UICollectionView {
        let views = try visibleViews(in: controller.view)
        let forms = views.compactMap { $0 as? UICollectionView }.filter { $0.bounds.height > 300 }
        try expectLayout(forms.count == 1)
        return try XCTUnwrap(forms.first)
    }

    private func rowCounts(in form: UICollectionView) -> [Int] {
        (0..<form.numberOfSections).map { form.numberOfItems(inSection: $0) }.filter { $0 > 0 }
    }

    private func visibleRowCounts(in form: UICollectionView) -> [Int] {
        let visible = form.indexPathsForVisibleItems
        return (0..<form.numberOfSections).compactMap { section in
            guard form.numberOfItems(inSection: section) > 0 else { return nil }
            return visible.filter { $0.section == section }.count
        }
    }

    private func owns(_ root: UIViewController, screen: String) -> Bool {
        switch root {
        case is UIHostingController<iOSStartupFailureView>:
            return screen == "startup" && store.status == .signedOut
        case is UIHostingController<PrivacyCoverView>:
            return screen == "privacy" && store.status == .signedOut
        case is UIHostingController<iOSSignInView>:
            let expected = auth.isTwoFactorSheetPresented ? "two-step" : "sign-in"
            return screen == expected && store.status == .signedOut
        case is UIHostingController<iOSLockView>:
            return screen == "lock" && store.status == .locked
        case is UIHostingController<iOSWatchtowerView>:
            return screen == "watchtower" && store.status == .unlocked
        case is UIHostingController<iOSSettingsView>:
            let states = ["settings-checking", "settings-enabled", "settings-disabled", "settings-unavailable"]
            let top = destination.phone && screen == "settings-top"
            return (top || states.contains(screen)) && store.status == .unlocked
        case is UIHostingController<iOSVaultListView>:
            guard store.status == .unlocked else { return false }
            if screen == "vault" || screen == "large-type" { return true }
            return items.contains { screen == "detail-" + $0.id || screen == "editor-" + $0.id }
        default:
            return false
        }
    }

    private func record(_ screen: String, root: UIViewController, title: String? = nil) async throws {
        checkpoint("validate", at: position)
        try expectLayout(owns(root, screen: screen) && window.rootViewController === root)
        try expectLayout(window.windowScene === destination.scene && !window.isUserInteractionEnabled, stage: "scene")
        try expectLayout(UIApplication.shared.connectedScenes.count == 1, stage: "scene")
        try expectLayout(destination.scene.activationState == .foregroundActive && !window.isHidden)
        try expectLayout(window.bounds.size == destination.size && window.traitCollection.displayScale == destination.scale)
        try expectLayout(window.traitCollection.userInterfaceIdiom == (destination.phone ? .phone : .pad))
        try expectLayout(window.traitCollection.horizontalSizeClass == (destination.phone ? .compact : .regular))
        try expectLayout(window.traitCollection.userInterfaceStyle == style)
        let sheet = screen.hasPrefix("editor-") || screen == "two-step"
        let presented = sheet || screen == "large-type"
        try expectLayout((root.presentedViewController != nil) == presented)
        let controller = root.presentedViewController ?? root
        let view = try XCTUnwrap(controller.viewIfLoaded)
        try expectLayout(controller.presentedViewController == nil && controller.transitionCoordinator == nil)
        try expectLayout(view.window === window && !view.isHidden && view.alpha == 1)
        try expectLayout(view.traitCollection.userInterfaceStyle == style && !(controller is UIAlertController))
        let views = try visibleViews(in: view)
        if let title {
            let bars = views.compactMap { $0 as? UINavigationBar }
            try expectLayout(bars.contains { $0.topItem?.title == title })
        }
        let fields = views.compactMap { $0 as? UITextField }
        try expectLayout(fields.allSatisfy { ($0.text ?? "").isEmpty })
        if screen == "sign-in" {
            try expectLayout(fields.count >= 3 && fields.contains { $0.isSecureTextEntry })
        } else if screen == "lock" {
            try expectLayout(fields.contains { $0.isSecureTextEntry })
        } else if screen == "two-step" {
            try expectLayout(fields.contains { $0.textContentType == .oneTimeCode })
        }
        try expectLayout(auth.email.isEmpty && auth.serverUrl.isEmpty && auth.masterPassword.isEmpty)
        try expectLayout(auth.unlockPassword.isEmpty && auth.twoFactorCode.isEmpty)
        try expectLayout(engine.expectedMasterPassword.isEmpty && engine.storedUserKey.isEmpty)
        try expectLayout(!store.showWebsiteIcons && !store.automaticSyncEnabled && store.profile == nil)
        try expectLayout(store.email == nil && store.baseUrl == nil && store.folders.isEmpty && store.deletedItems.isEmpty)
        try expectLayout(engine.storedSessionTokens == nil && engine.storedSshPrivateKeys.isEmpty && backend.itemCount == 0)
        try expectLayout(!banner.isVisible && engine.syncCallCount == 0)
        if store.status == .unlocked {
            try expectLayout(store.items == items && items.allSatisfy { store.itemVersion(matching: $0) != nil })
        } else {
            try expectLayout(store.items.isEmpty)
        }
        let safe = window.safeAreaLayoutGuide.layoutFrame
        try expectLayout(safe.minY > 0 && safe.maxY < window.bounds.maxY, stage: "geometry")
        let bounds = view.convert(safe, from: window).intersection(view.bounds)
        try expectLayout(view.bounds.contains(bounds) && bounds.height > bounds.width, stage: "geometry")
        if sheet {
            let minimum = destination.phone ? CGSize(width: 350, height: 550) : CGSize(width: 450, height: 500)
            try expectLayout(bounds.width >= minimum.width && bounds.height >= minimum.height, stage: "geometry")
        } else {
            try expectLayout(bounds.size == safe.size && bounds.width == destination.size.width, stage: "geometry")
            try expectLayout(bounds.height >= 450, stage: "geometry")
        }
        let appearance = style == .light ? "light" : "dark"
        let name = "\(destination.form)-\(appearance)-\(screen)"
        try expectLayout(images[name] == nil)
        checkpoint("render", at: position)
        let candidate = try autoreleasepool {
            let format = UIGraphicsImageRendererFormat()
            format.scale = destination.scale
            format.preferredRange = .standard
            format.opaque = true
            var complete = false
            let png = UIGraphicsImageRenderer(bounds: bounds, format: format).pngData { _ in
                complete = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            try expectLayout(complete && !png.isEmpty && png.count <= 4_000_000, stage: "render")
            return png
        }
        if !destination.phone && screen.hasPrefix("detail-") {
            let proof = try XCTUnwrap(detailProof)
            let vault = try XCTUnwrap(root as? UIHostingController<iOSVaultListView>)
            let model = vault.rootView.splitViewModel
            let current = try XCTUnwrap(model.selectedItem(in: store))
            try expectLayout(screen == "detail-" + current.id && model.openVaultItemId == current.id, stage: "selection")
            switch proof {
            case .verified(let item):
                try expectLayout(current == item, stage: "selection")
            case .pending(let item, let mounted):
                try expectLayout(current == item, stage: "selection")
                let imageRect = view.convert(bounds, to: window)
                try await checkRenderedTitle(candidate, in: imageRect, expected: item.name, mounted: mounted)
                try expectLayout(window.rootViewController === vault && destination.scene.keyWindow === window,
                                 stage: "scene")
                try expectLayout(destination.scene.activationState == .foregroundActive && !window.isHidden,
                                 stage: "scene")
                try expectLayout(view.window === window && view.traitCollection.userInterfaceStyle == style)
                try expectLayout(vault.presentedViewController == nil && vault.transitionCoordinator == nil)
                try expectLayout(model.selectedItem(in: store) == item && model.openVaultItemId == item.id,
                                 stage: "selection")
            }
            detailProof = nil
        }
        images[name] = candidate
        checkpoint("recorded", at: position)
    }
}
#endif
