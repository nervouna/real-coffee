import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

private struct SignInActionStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .background(SignInControlProbe(kind: .action).allowsHitTesting(false))
    }
}

private struct SignInProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        ProgressView(configuration)
            .background(SignInControlProbe(kind: .progress).allowsHitTesting(false))
    }
}

private struct SignInControlProbe: UIViewRepresentable {
    enum Kind {
        case action, progress
    }

    final class Action: UIView {
        var enabled: Bool?
    }

    final class Progress: UIView {}

    let kind: Kind

    func makeUIView(context: Context) -> UIView {
        switch kind {
        case .action: Action()
        case .progress: Progress()
        }
    }

    func updateUIView(_ view: UIView, context: Context) {
        if let action = view as? Action {
            action.enabled = context.environment.isEnabled
        }
    }
}

final class iOSEntryLayoutTests: XCTestCase {
    @MainActor
    func testWatchtowerOverviewAndFindingsOccupySeparateNativeSections() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            iOSTestFixtures.login(
                id: "summary-login", name: "Northwind", username: nil, password: nil,
                totp: " ", uri: "https://northwind.example"
            ),
        ]
        harness.engine.storedLastSyncAtMs = 1_765_000_000_000
        harness.engine.currentStatus = .unlocked
        try await harness.store.bootstrap()
        XCTAssertEqual(harness.store.status, .unlocked)
        XCTAssertEqual(harness.store.items.count, 1)
        let window = try makeWindow()
        defer { window.isHidden = true }
        for width in [UIUserInterfaceSizeClass.compact, .regular] {
            let view = iOSWatchtowerView(
                store: harness.store, splitViewModel: VaultSplitViewModel(userDefaults: harness.userDefaults),
                clipboardBanner: ClipboardBannerController()
            )
            let style: UIUserInterfaceStyle = width == .compact ? .light : .dark
            let host = mount(view, in: window, width: width, style: style)
            if width == .compact { host.frame.size.width = window.bounds.width }
            let groups = try await rows(in: window, expecting: [1, 1, 1, 1, 1, 1])
            let list = try XCTUnwrap(descendant(UICollectionView.self, in: host))
            XCTAssertEqual(list.traitCollection.horizontalSizeClass, width)
            XCTAssertEqual(list.traitCollection.userInterfaceStyle, style)
            let cells = try groups.map { try XCTUnwrap($0.first) }
            XCTAssertEqual(cells.count, 6)
            let overview = try XCTUnwrap(cells.first)
            XCTAssertGreaterThan(overview.bounds.height, 2 * 44)
            XCTAssertLessThan(overview.bounds.height, 6 * 44)
            for cell in cells {
                let index = try XCTUnwrap(list.indexPath(for: cell))
                let frame = cell.convert(cell.bounds, to: list)
                XCTAssertFalse(frame.isEmpty)
                XCTAssertTrue(list.bounds.contains(frame))
                XCTAssertGreaterThanOrEqual(frame.height, 44)
                XCTAssertEqual(frame.minX, overview.frame.minX, accuracy: 1)
                XCTAssertEqual(frame.maxX, overview.frame.maxX, accuracy: 1)
                let center = CGPoint(x: frame.midX, y: frame.midY)
                XCTAssertEqual(list.indexPathForItem(at: center), index)
            }
            for (above, below) in zip(cells, cells.dropFirst()) {
                let earlier = try XCTUnwrap(list.indexPath(for: above))
                let later = try XCTUnwrap(list.indexPath(for: below))
                XCTAssertLessThan(earlier.section, later.section)
                XCTAssertLessThan(above.frame.maxY, below.frame.minY)
                let upper = above.contentView.convert(above.contentView.bounds, to: list)
                let lower = below.contentView.convert(below.contentView.bounds, to: list)
                XCTAssertFalse(upper.isEmpty || lower.isEmpty)
                XCTAssertLessThan(upper.maxY, lower.minY)
            }
        }
    }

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
                .buttonStyle(SignInActionStyle())
                .progressViewStyle(SignInProgressStyle())
                mount(signIn, in: window, width: width, style: style)
                let blank = try await rows(in: window, expecting: [1, 3, 1]) { groups in
                    self.submitRow(groups[2][0], isBusy: false)
                }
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
                let busy = try await rows(in: window, expecting: [1, 3, 1]) { groups in
                    self.submitRow(groups[2][0], isBusy: true)
                }
                XCTAssertEqual(busy[2][0].bounds.height, actionHeight, accuracy: 1)

                auth.isLoading = false
                await iOSSignInView.performSignIn(
                    store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
                )
                XCTAssertEqual(auth.errorMessage, "Enter your Vaultwarden server URL.")
                let invalid = try await rows(in: window, expecting: [1, 3, 1, 1]) { groups in
                    self.submitRow(groups[3][0], isBusy: false)
                }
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
    private func submitRow(_ row: UICollectionViewCell, isBusy: Bool) -> Bool {
        func frame(of marker: UIView) -> CGRect? {
            guard marker.window != nil, !marker.bounds.isEmpty else { return nil }
            var ancestor: UIView? = marker
            while let view = ancestor {
                guard !view.isHidden, view.alpha > 0 else { return nil }
                if view === row { return marker.convert(marker.bounds, to: row) }
                ancestor = view.superview
            }
            return nil
        }

        guard let action = descendant(SignInControlProbe.Action.self, in: row),
              action.enabled == !isBusy, let buttonFrame = frame(of: action),
              row.bounds.insetBy(dx: -1, dy: -1).contains(buttonFrame) else { return false }
        guard let progress = descendant(SignInControlProbe.Progress.self, in: row) else { return !isBusy }
        guard isBusy, let progressFrame = frame(of: progress) else { return false }
        return buttonFrame.insetBy(dx: -1, dy: -1).contains(progressFrame)
    }

    @MainActor
    func testRegularWidthVerificationFieldCentersSixAndThreeColumns() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let window = try makeWindow()
        defer { window.isHidden = true }
        let auth = AuthViewModel()
        auth.twoFactorChallenge = FfiTwoFactorChallenge(
            providers: [.authenticator, .email], providerDataJson: "{}", error: "", errorDescription: ""
        )
        auth.isTwoFactorSheetPresented = true
        let sheet = iOSTwoFactorChallengeSheet(
            store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
        )
        let column = mount(sheet, in: window, width: .regular, style: .light)
        let layouts: [(UIContentSizeCategory, CGFloat)] = [
            (.large, 472), (.accessibilityExtraExtraExtraLarge, 232),
        ]
        for (category, width) in layouts {
            window.traitOverrides.preferredContentSizeCategory = category
            var previous: CGRect?
            let form = try await rows(in: window, expecting: [1, 2]) { groups in
                let cell = groups[0][0]
                guard let field = self.descendant(UITextField.self, in: cell),
                      field.traitCollection.preferredContentSizeCategory == category else { return false }
                let frame = field.convert(field.bounds, to: column)
                defer { previous = frame }
                return !frame.isEmpty && previous == frame
            }
            let row = form[0][0]
            let entry = try XCTUnwrap(descendant(UITextField.self, in: row))
            let frame = entry.convert(entry.bounds, to: column)
            XCTAssertEqual(column.bounds.width, 834, accuracy: 1)
            XCTAssertEqual(entry.traitCollection.horizontalSizeClass, .regular)
            XCTAssertEqual(entry.textContentType, .oneTimeCode)
            XCTAssertEqual(frame.width, width, accuracy: 1)
            XCTAssertEqual(frame.midX, column.bounds.midX, accuracy: 1)
            XCTAssertTrue(column.bounds.contains(frame))
            XCTAssertGreaterThan(row.bounds.width, 472)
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
    @discardableResult
    private func mount(
        _ content: some View, in window: UIWindow, width: UIUserInterfaceSizeClass, style: UIUserInterfaceStyle
    ) -> UIView {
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
        return host.view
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
