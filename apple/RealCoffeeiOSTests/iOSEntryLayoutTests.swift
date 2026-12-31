import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSEntryLayoutTests: XCTestCase {
    @MainActor
    func testBlankSignInLoadingAndInlineErrorsAtBothWidths() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let window = try makeWindow()
        defer { window.isHidden = true }
        for width in [UIUserInterfaceSizeClass.compact, .regular] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let auth = AuthViewModel()
                auth.serverUrl = ""
                let signIn = iOSSignInView(
                    store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
                )
                mount(signIn, in: window, width: width, style: style)
                let blank = try await rows(in: window, expecting: [1, 3, 1])
                let fields = try blank[1].map { cell in
                    try XCTUnwrap(descendant(UITextField.self, in: cell))
                }
                XCTAssertEqual(blank[1][0].traitCollection.horizontalSizeClass, width)
                XCTAssertEqual(blank[1][0].traitCollection.userInterfaceStyle, style)
                for row in blank[1] {
                    XCTAssertEqual(row.frame.minX, blank[2][0].frame.minX, accuracy: 1)
                    XCTAssertEqual(row.frame.maxX, blank[2][0].frame.maxX, accuracy: 1)
                }
                XCTAssertEqual(fields.map { $0.isSecureTextEntry }, [false, false, true])
                XCTAssertTrue(fields.allSatisfy { ($0.text ?? "").isEmpty })
                XCTAssertEqual(fields[0].keyboardType, .URL)
                XCTAssertEqual(fields[1].keyboardType, .emailAddress)
                let actionHeight = blank[2][0].bounds.height
                XCTAssertGreaterThanOrEqual(actionHeight, 44)

                auth.isLoading = true
                await iOSSignInView.performSignIn(
                    store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
                )
                XCTAssertNil(auth.errorMessage)
                let busy = try await rows(in: window, expecting: [1, 3, 1])
                XCTAssertEqual(busy[2][0].bounds.height, actionHeight, accuracy: 1)

                auth.isLoading = false
                await iOSSignInView.performSignIn(
                    store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
                )
                XCTAssertEqual(auth.errorMessage, "Enter your Vaultwarden server URL.")
                let invalid = try await rows(in: window, expecting: [1, 3, 1, 1])
                let height = invalid[2][0].bounds.height
                auth.errorMessage = longError
                window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
                let expanded = try await rows(in: window, expecting: [1, 3, 1, 1]) { groups in
                    groups[2][0].bounds.height > height
                }
                XCTAssertLessThanOrEqual(expanded[2][0].frame.maxY, expanded[3][0].frame.minY)
                XCTAssertGreaterThanOrEqual(expanded[3][0].bounds.height, 44)
                XCTAssertEqual(harness.store.status, .signedOut)
            }
        }
    }

    @MainActor
    func testLockedFormKeepsThePasswordAndActionOnEitherSideOfTheError() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.currentStatus = .locked
        try await harness.store.bootstrap()
        XCTAssertEqual(harness.store.status, .locked)
        XCTAssertFalse(harness.store.canUnlockWithBiometrics)
        let window = try makeWindow()
        defer { window.isHidden = true }
        let lifecycle = iOSAppLifecycleCoordinator(store: harness.store, userDefaults: harness.userDefaults)
        for width in [UIUserInterfaceSizeClass.compact, .regular] {
            let auth = AuthViewModel()
            let lock = iOSLockView(store: harness.store, authViewModel: auth, lifecycleCoordinator: lifecycle)
            mount(lock, in: window, width: width, style: .dark)
            let blank = try await rows(in: window, expecting: [1, 2, 1])
            let field = try XCTUnwrap(descendant(UITextField.self, in: blank[1][0]))
            XCTAssertEqual(field.traitCollection.horizontalSizeClass, width)
            XCTAssertTrue(field.isSecureTextEntry)
            XCTAssertEqual(field.returnKeyType, .go)
            auth.errorMessage = longError
            window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
            let form = try await rows(in: window, expecting: [1, 3, 1]) { groups in
                groups[1][1].bounds.height > groups[1][2].bounds.height
            }
            let group = form[1]
            let input = try XCTUnwrap(descendant(UITextField.self, in: group[0]))
            XCTAssertTrue(input.isSecureTextEntry)
            XCTAssertLessThanOrEqual(group[0].frame.maxY, group[1].frame.minY)
            XCTAssertLessThanOrEqual(group[1].frame.maxY, group[2].frame.minY)
            XCTAssertGreaterThanOrEqual(group[2].bounds.height, 44)
            XCTAssertEqual(harness.store.status, .locked)
        }
    }

    @MainActor
    func testPrivacyCoverIsOpaqueAcrossBothAppearancesAndContentSizes() throws {
        for scheme in [ColorScheme.light, .dark] {
            for size in [DynamicTypeSize.large, .accessibility5] {
                let cover = PrivacyCoverView()
                    .frame(width: 320, height: 480)
                    .environment(\.colorScheme, scheme)
                    .dynamicTypeSize(size)
                let renderer = ImageRenderer(content: cover)
                renderer.scale = 1
                let image = try XCTUnwrap(renderer.cgImage)
                XCTAssertEqual(image.width, 320)
                XCTAssertEqual(image.height, 480)
                var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
                try bytes.withUnsafeMutableBytes { buffer in
                    let context = try XCTUnwrap(CGContext(
                        data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                        bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                    ))
                    context.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 480))
                }
                XCTAssertTrue(stride(from: 3, to: bytes.count, by: 4).allSatisfy { bytes[$0] == 255 })
            }
        }
    }

    private let longError = "The server is temporarily unavailable. Check the server address and try again."

    @MainActor
    private func makeWindow() throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return UIWindow(windowScene: try XCTUnwrap(scenes.first))
    }

    @MainActor
    private func mount(
        _ content: some View, in window: UIWindow, width: UIUserInterfaceSizeClass, style: UIUserInterfaceStyle
    ) {
        window.traitOverrides.preferredContentSizeCategory = .large
        window.overrideUserInterfaceStyle = style
        let container = UIViewController()
        window.rootViewController = container
        let host = UIHostingController(rootView: content)
        host.traitOverrides.horizontalSizeClass = width
        container.addChild(host)
        container.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: width == .regular ? 834 : 390, height: 1280)
        host.didMove(toParent: container)
        window.isHidden = false
    }

    @MainActor
    private func descendant<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for view in root.subviews {
            if let match = descendant(type, in: view) { return match }
        }
        return nil
    }

    @MainActor
    private func rows(
        in window: UIWindow, expecting counts: [Int],
        file: StaticString = #filePath, line: UInt = #line,
        ready: ([[UICollectionViewCell]]) -> Bool = { _ in true }
    ) async throws -> [[UICollectionViewCell]] {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try await Task.sleep(for: .milliseconds(60))
            window.layoutIfNeeded()
            guard let list = descendant(UICollectionView.self, in: window),
                  list.traitCollection.userInterfaceStyle == window.overrideUserInterfaceStyle,
                  list.traitCollection.preferredContentSizeCategory == window.traitCollection.preferredContentSizeCategory
            else { continue }
            let sections = (0..<list.numberOfSections).filter { list.numberOfItems(inSection: $0) > 0 }
            guard sections.map({ list.numberOfItems(inSection: $0) }) == counts else { continue }
            var groups = [[UICollectionViewCell]]()
            for section in sections {
                let cells = (0..<list.numberOfItems(inSection: section)).compactMap { index in
                    list.cellForItem(at: IndexPath(item: index, section: section))
                }
                groups.append(cells)
            }
            if groups.map(\.count) == counts, ready(groups) { return groups }
        } while ContinuousClock.now < deadline
        XCTFail("Entry form did not settle", file: file, line: line)
        throw CancellationError()
    }
}
