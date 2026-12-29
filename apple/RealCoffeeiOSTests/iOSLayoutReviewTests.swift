#if DEBUG && IOS_LAYOUT_REVIEW && targetEnvironment(simulator)
import CryptoKit
import SwiftUI
import XCTest
@testable import RealCoffeeKit
@testable import RealCoffeeiOS

final class iOSLayoutReviewTests: XCTestCase {
    @MainActor
    func testSyntheticLayouts() async throws {
        try verifyRun()
        let destination = try await LayoutDestination()
        var images: [String: Data] = [:]
        for style in [UIUserInterfaceStyle.light, .dark] {
            try verifyRun()
            let fixture = try LayoutFixture(destination: destination, style: style)
            do {
                try await fixture.collect()
            } catch {
                await fixture.close()
                throw error
            }
            await fixture.close()
            for (name, image) in fixture.images {
                try expectLayout(images[name] == nil)
                images[name] = image
            }
        }
        try verifyRun()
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

private func expectLayout(
    _ condition: Bool, stage: StaticString = "state", file: StaticString = #filePath, line: UInt = #line
) throws {
    guard condition else {
        XCTFail("Layout stage: \(stage)", file: file, line: line)
        throw CancellationError()
    }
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

    func close() async {
        window.isHidden = true
        window.rootViewController = nil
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
        try expectLayout(store.status == .signedOut)
        let startup = try await mount(iOSStartupFailureView(message: "Setup unavailable."))
        try record("startup", root: startup)
        let privacy = try await mount(PrivacyCoverView())
        try record("privacy", root: privacy)
        let signIn = try await mount(iOSSignInView(store: store, authViewModel: auth, userDefaults: defaults))
        try record("sign-in", root: signIn, title: "Sign In")
        auth.twoFactorChallenge = FfiTwoFactorChallenge(
            providers: [.authenticator, .email], providerDataJson: "{}", error: "", errorDescription: ""
        )
        auth.isTwoFactorSheetPresented = true
        try await settlePresentation()
        try record("two-step", root: signIn, title: "Two-Step")
        auth.cancelTwoFactor()
        try await settlePresentation()
        try expectLayout(signIn.presentedViewController == nil)
        window.rootViewController = nil

        let lifecycle = iOSAppLifecycleCoordinator(store: store, userDefaults: defaults)
        engine.currentStatus = .locked
        try await store.bootstrap()
        try expectLayout(store.status == .locked && !store.canUnlockWithBiometrics)
        let lock = try await mount(iOSLockView(store: store, authViewModel: auth, lifecycleCoordinator: lifecycle))
        try record("lock", root: lock, title: "Locked")
        window.rootViewController = nil

        engine.storedItems = items
        engine.storedLastSyncAtMs = 1_765_000_000_000
        engine.currentStatus = .unlocked
        try await store.bootstrap()
        try expectLayout(store.status == .unlocked && store.items.count == items.count)
        try await vault()
        let watchtower = try await mount(iOSWatchtowerView(
            store: store, splitViewModel: VaultSplitViewModel(userDefaults: defaults), clipboardBanner: banner
        ))
        let summary = try form(in: watchtower)
        try expectLayout(summary.visibleCells.count >= 6 && summary.numberOfSections >= 6)
        try expectLayout(rowCounts(in: summary).first == 6 && visibleRowCounts(in: summary).first == 6)
        try record("watchtower", root: watchtower, title: "Watchtower")
        for state in ["checking", "enabled", "disabled", "unavailable"] {
            try await settings(state: state, lifecycle: lifecycle)
        }
        try expectLayout(images.count == (destination.phone ? 25 : 24))
    }

    private func vault() async throws {
        let model = VaultSplitViewModel(userDefaults: defaults)
        let root = try await mount(iOSVaultListView(store: store, splitViewModel: model, clipboardBanner: banner))
        let list = try form(in: root)
        try expectLayout(model.filteredItems(in: store).count == items.count && model.openVaultItemId == nil)
        try expectLayout(rowCounts(in: list) == [1, items.count] && list.visibleCells.count >= items.count)
        try expectLayout(visibleRowCounts(in: list) == [1, items.count])
        try expectLayout(destination.phone ? list.bounds.width > 390 : (320...490).contains(list.bounds.width))
        try record("vault", root: root, title: "Vault")
        let editorRows = [
            "login": [5, 3, 2, 2, 1], "api": [4, 5, 2, 1], "note": [5, 2, 1],
            "card": [5, 5, 2, 1], "identity": [5, 6, 9, 3, 2, 1], "ssh": [5, 2, 2, 1],
        ]
        for item in items {
            model.openVaultItemId = item.id
            try await settlePresentation()
            let access = try XCTUnwrap(iOSDetailAccess(store: store, splitViewModel: model, item: item, showsVaultItem: true))
            try expectLayout(access.canReadFields && access.item?.id == item.id)
            let scrolls = views(UIScrollView.self, in: root.view)
            let detail = scrolls.contains { scroll in
                let frame = scroll.convert(scroll.bounds, to: window).intersection(window.bounds)
                return !(scroll is UICollectionView) && frame.height > 400 && frame.width > 320
                    && scroll.contentSize.height > 120 && (destination.phone || frame.minX >= 300)
            }
            try expectLayout(detail)
            try record("detail-" + item.id, root: root)
            if item.cipherType == .secureNote {
                let present = try XCTUnwrap(access.largeTypeAction("field-0"))
                present()
                try await settlePresentation()
                let masked = LargeTypeValue(label: "Example", value: "••••••••")
                try expectLayout(access.canReadFields && model.presentedLargeType(store: store) == masked)
                try record("large-type", root: root, title: masked.label)
                model.dismissLargeType()
                try await settlePresentation()
                try expectLayout(root.presentedViewController == nil)
            }
            model.closeVaultItem(store: store)
            try await settlePresentation()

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
            try record("editor-" + item.id, root: root, title: title)
            model.presentedEditorMode = nil
            try await settlePresentation()
            try expectLayout(root.presentedViewController == nil)
        }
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
                try record("settings-top", root: root, title: "Settings")
            }
            let bottom = form.contentSize.height - form.bounds.height + form.adjustedContentInset.bottom
            form.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            try await settlePresentation()
        }
        covered.formUnion(visibleRows())
        try expectLayout(Set(paths.suffix(autoFillRows + 1)).isSubset(of: covered))
        if state == "disabled" { try expectLayout(covered == Set(paths)) }
        try record("settings-" + state, root: root, title: "Settings")
    }

    private func mount<Content: View>(_ content: Content) async throws -> UIViewController {
        let root = UIHostingController(rootView: content)
        window.rootViewController = root
        window.isHidden = false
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
        throw CancellationError()
    }

    private func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        guard !view.isHidden, view.alpha > 0, view.window === window else { return [] }
        var result: [T] = []
        if let match = view as? T { result.append(match) }
        for child in view.subviews {
            result.append(contentsOf: views(type, in: child))
        }
        return result
    }

    private func form(in controller: UIViewController) throws -> UICollectionView {
        let forms = views(UICollectionView.self, in: controller.view).filter { $0.bounds.height > 300 }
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

    private func record(_ screen: String, root: UIViewController, title: String? = nil) throws {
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
        if let title {
            let bars = views(UINavigationBar.self, in: view)
            try expectLayout(bars.contains { $0.topItem?.title == title })
        }
        let fields = views(UITextField.self, in: view)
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
        images[name] = try autoreleasepool {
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
    }
}
#endif
