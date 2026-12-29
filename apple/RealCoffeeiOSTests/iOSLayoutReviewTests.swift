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
        try verifySplitGeometry()
        var images: [String: Data] = [:]
        for style in [UIUserInterfaceStyle.light, .dark] {
            try verifyRun()
            let fixture = try LayoutFixture(destination: destination, style: style)
            do {
                try await fixture.collect()
            } catch {
                fixture.reportPosition()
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

private enum VaultIssue: String {
    case transition, selection, list, overlap, inset, unstable
    case transformedHeight, viewportWidth, viewportHeight, clippedWidth, clippedHeight
    case split, collapsed, column, scroll, frameWidth, frameHeight, rawHeight
    case missingBody, bodyWidth, bodyHeight, visibleHeight, visibleWidth, extentMismatch
    case headingMissing, headingMismatch, headingClipped, ambiguous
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

private func headingEvidence(
    expected: String, titles: Set<String>, header: String?, aligned: Bool
) -> VaultIssue? {
    if !titles.isEmpty && titles != [expected] { return .headingMismatch }
    if let header { return header == expected ? nil : .headingMismatch }
    guard titles.contains(expected) else { return .headingMissing }
    return aligned ? nil : .extentMismatch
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
    try expectLayout(headingEvidence(expected: "A", titles: ["A"], header: nil, aligned: true) == nil)
    try expectLayout(headingEvidence(expected: "A", titles: [], header: "A", aligned: false) == nil)
    try expectLayout(headingEvidence(expected: "A", titles: [], header: nil, aligned: true) == .headingMissing)
    try expectLayout(headingEvidence(expected: "A", titles: ["A"], header: "B", aligned: true) == .headingMismatch)
    try expectLayout(headingEvidence(expected: "A", titles: ["B"], header: "A", aligned: true) == .headingMismatch)
    try expectLayout(headingEvidence(expected: "A", titles: ["A"], header: nil, aligned: false) == .extentMismatch)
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
    private var phase: StaticString?
    private var variant = "none"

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

    func reportPosition() {
        guard let phase else { return }
        let appearance = style == .light ? "light" : "dark"
        XCTFail("Layout position: \(appearance) \(phase) \(variant)")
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
        phase = "vault"
        try await vault()
        phase = "watchtower"
        variant = "none"
        let watchtower = try await mount(iOSWatchtowerView(
            store: store, splitViewModel: VaultSplitViewModel(userDefaults: defaults), clipboardBanner: banner
        ))
        let summary = try form(in: watchtower)
        try expectLayout(summary.visibleCells.count >= 6 && summary.numberOfSections >= 6)
        try expectLayout(rowCounts(in: summary).first == 6 && visibleRowCounts(in: summary).first == 6)
        try record("watchtower", root: watchtower, title: "Watchtower")
        for state in ["checking", "enabled", "disabled", "unavailable"] {
            phase = "settings"
            variant = state
            try await settings(state: state, lifecycle: lifecycle)
        }
        try expectLayout(images.count == (destination.phone ? 25 : 24))
    }

    private func vault() async throws {
        let model = VaultSplitViewModel(userDefaults: defaults)
        let root = try await mount(
            iOSVaultListView(store: store, splitViewModel: model, clipboardBanner: banner),
            makeKey: !destination.phone
        )
        try await waitForVault(root, model: model)
        let list = try form(in: root)
        try expectLayout(model.filteredItems(in: store).count == items.count && model.openVaultItemId == nil)
        try expectLayout(rowCounts(in: list) == [1, items.count] && list.visibleCells.count >= items.count)
        try expectLayout(visibleRowCounts(in: list) == [1, items.count])
        try expectLayout(destination.phone ? list.bounds.width > 390 : (320...490).contains(list.bounds.width))
        try record("vault", root: root, title: "Vault")
        for item in items {
            phase = "detail"
            variant = try kind(of: item)
            try expectLayout(variant == item.id)
            model.openVaultItemId = item.id
            try await settlePresentation()
            try await waitForVault(root, model: model, selected: item)
            let access = try XCTUnwrap(iOSDetailAccess(store: store, splitViewModel: model, item: item, showsVaultItem: true))
            try expectLayout(access.canReadFields && access.item?.id == item.id)
            let other = try XCTUnwrap(items.first { $0.id != item.id })
            let unrelated = iOSDetailAccess(store: store, splitViewModel: model, item: other, showsVaultItem: true)
            try expectLayout(unrelated == nil, stage: "selection")
            try record("detail-" + item.id, root: root)
            if item.cipherType == .secureNote {
                phase = "large-type"
                let present = try XCTUnwrap(access.largeTypeAction("field-0"))
                present()
                try await settlePresentation()
                let masked = LargeTypeValue(label: "Example", value: "••••••••")
                try expectLayout(access.canReadFields && model.presentedLargeType(store: store) == masked)
                try record("large-type", root: root, title: masked.label)
                phase = "close-large-type"
                model.dismissLargeType()
                try await settlePresentation()
                try expectLayout(root.presentedViewController == nil)
                try await waitForVault(root, model: model, selected: item)
            }
            phase = "close-detail"
            model.closeVaultItem(store: store)
            try await settlePresentation()
            try await waitForVault(root, model: model)
        }

        let editorRows = [
            "login": [5, 3, 2, 2, 1], "api": [4, 5, 2, 1], "note": [5, 2, 1],
            "card": [5, 5, 2, 1], "identity": [5, 6, 9, 3, 2, 1], "ssh": [5, 2, 2, 1],
        ]
        for item in items {
            phase = "editor"
            variant = try kind(of: item)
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
            phase = "close-editor"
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
            window.layoutIfNeeded()
            let issues = vaultIssues(root, model: model, selected: selected)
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
    ) -> Set<VaultIssue> {
        guard window.rootViewController === root, let loaded = root.viewIfLoaded, loaded.window === window,
              destination.phone || destination.scene.keyWindow === window,
              root.presentedViewController == nil, !transitioning(root),
              model.presentedEditorMode == nil, model.presentedLargeType(store: store) == nil
        else { return [.transition] }
        guard root.rootView.store === store, root.rootView.splitViewModel === model,
              model.openVaultItemId == selected?.id, model.selectedItemId == selected?.id,
              model.selectedItem(in: store) == selected
        else { return [.selection] }
        var sidebar: CGRect?
        var detail = loaded
        if selected == nil || !destination.phone {
            let forms = views(UICollectionView.self, in: root.view).filter { $0.bounds.height > 300 }
            guard forms.count == 1, let list = forms.first, !list.isDecelerating,
                  rowCounts(in: list) == [1, items.count], visibleRowCounts(in: list) == [1, items.count]
            else { return [.list] }
            if !destination.phone {
                let visible = safeFrame(list)
                guard (320...490).contains(list.bounds.width), visible.width >= 300,
                      visible.height > 400, visible.minX < 100 else { return [.list] }
                sidebar = visible
                if let selected, let issue = rowIssue(selected, in: list, visible: visible, model: model) {
                    return [issue]
                }
                guard let split = splitContaining(list, in: root) else { return [.split] }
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
        var matches = 0
        for scroll in views(UIScrollView.self, in: root.view) where !(scroll is UICollectionView) {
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
                let issues = bodyIssues(in: scroll, frame: frame, sidebar: sidebar, item: selected)
                if !issues.isEmpty {
                    rejected.formUnion(issues)
                    continue
                }
            }
            matches += 1
        }
        if matches > 1 { rejected.insert(.ambiguous) }
        if matches == 1 && rejected.isDisjoint(with: [.headingMismatch, .ambiguous]) { return [] }
        return rejected.isEmpty ? [.scroll] : rejected
    }

    private func splitContaining(_ list: UIView, in controller: UIViewController) -> UISplitViewController? {
        if let split = controller as? UISplitViewController { return split }
        for child in controller.children {
            guard let view = child.viewIfLoaded, list.isDescendant(of: view) else { continue }
            if let split = splitContaining(list, in: child) { return split }
        }
        return nil
    }

    private func bodyIssues(
        in scroll: UIScrollView, frame: CGRect, sidebar: CGRect, item: FfiVaultItem
    ) -> Set<VaultIssue> {
        let safe = safeFrame(scroll)
        let adjusted = scroll.convert(scroll.bounds.inset(by: scroll.adjustedContentInset), to: window)
        let titles = navigationTitles(for: scroll)
        var issues = Set<VaultIssue>()
        var bodies = scroll.subviews
        while let body = bodies.popLast() {
            guard body.window === window, !body.isHidden, body.alpha > 0, !(body is UIScrollView) else { continue }
            let bounds = body.convert(body.bounds, to: window)
            let geometry = DetailGeometry(frame: frame, safe: safe, adjusted: adjusted, content: bounds)
            if let issue = geometry.issue(beside: sidebar) {
                issues.insert(issue)
            } else {
                let visible = geometry.visible.intersection(safeFrame(body))
                if visible.height <= 120 {
                    issues.insert(.clippedHeight)
                } else if visible.width <= 320 {
                    issues.insert(.clippedWidth)
                } else if let issue = headingIssue(
                    in: body, visible: visible, item: item, titles: titles, height: scroll.contentSize.height
                ) {
                    issues.insert(issue)
                    if issue == .headingMismatch || issue == .ambiguous { return issues }
                } else {
                    return []
                }
            }
            bodies.append(contentsOf: body.subviews)
        }
        return issues.isEmpty ? [.missingBody] : issues
    }

    private func navigationTitles(for scroll: UIScrollView) -> Set<String> {
        var titles = Set<String>()
        var responder: UIResponder? = scroll
        while let current = responder, !(current is UISplitViewController) {
            if let controller = current as? UIViewController {
                let navigation = (controller as? UINavigationController) ?? controller.navigationController
                let top = navigation?.navigationBar.topItem
                var candidates = [top?.title, (top?.titleView as? UILabel)?.text]
                let stack: [UIViewController?] = [controller, navigation?.visibleViewController, navigation?.topViewController]
                for active in stack {
                    guard let active, let view = active.viewIfLoaded, scroll.isDescendant(of: view) else { continue }
                    candidates.append(active.title)
                    candidates.append(active.navigationItem.title)
                }
                for title in candidates {
                    if let title, items.contains(where: { $0.name == title }) { titles.insert(title) }
                }
            }
            responder = current.next
        }
        return titles
    }

    private func headingIssue(
        in body: UIView, visible: CGRect, item: FfiVaultItem, titles: Set<String>, height: CGFloat
    ) -> VaultIssue? {
        var nodes: [NSObject] = [body]
        var visited = Set<ObjectIdentifier>()
        var header: String?
        while let node = nodes.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            guard visited.count <= 256 else { return .ambiguous }
            if let view = node as? UIView {
                guard view.isDescendant(of: body), view.window === window, !view.isHidden,
                      view.alpha > 0, !view.accessibilityElementsHidden else { continue }
                for child in view.subviews { nodes.append(child) }
            }
            if let (title, rect) = heading(in: node) {
                guard !rect.isEmpty, visible.contains(rect), rect.minY < visible.minY + 120 else {
                    return .headingClipped
                }
                guard title == item.name else { return .headingMismatch }
                header = title
            }
            if let children = node.accessibilityElements, !children.isEmpty {
                guard children.count <= 128 else { return .ambiguous }
                nodes.append(contentsOf: children.compactMap { $0 as? NSObject })
            } else if let children = node.automationElements, !children.isEmpty {
                guard children.count <= 128 else { return .ambiguous }
                nodes.append(contentsOf: children.compactMap { $0 as? NSObject })
            } else {
                let count = node.accessibilityElementCount()
                if count > 0 && count != NSNotFound {
                    guard count <= 128 else { return .ambiguous }
                    for index in 0..<count {
                        if let child = node.accessibilityElement(at: index) as? NSObject { nodes.append(child) }
                    }
                }
            }
        }
        let aligned = abs(body.bounds.height - height) <= 1 / destination.scale
        return headingEvidence(expected: item.name, titles: titles, header: header, aligned: aligned)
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

    private func transitioning(_ controller: UIViewController) -> Bool {
        if controller.transitionCoordinator != nil { return true }
        for child in controller.children where child.viewIfLoaded?.window === window {
            if transitioning(child) { return true }
        }
        return false
    }

    private func safeFrame(_ view: UIView) -> CGRect {
        var area = view.convert(view.safeAreaLayoutGuide.layoutFrame, to: window)
        var ancestor = view.superview
        while let parent = ancestor {
            if parent.clipsToBounds || parent.safeAreaInsets.left > 0 || parent.safeAreaInsets.right > 0 {
                area = area.intersection(parent.convert(parent.safeAreaLayoutGuide.layoutFrame, to: window))
            }
            ancestor = parent.superview
        }
        return area.intersection(window.safeAreaLayoutGuide.layoutFrame)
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
        } else if let last = paths.last, !visibleRows().contains(last) {
            form.scrollToItem(at: last, at: .bottom, animated: false)
            try await settlePresentation()
        }
        covered.formUnion(visibleRows())
        try expectLayout(Set(paths.suffix(autoFillRows + 1)).isSubset(of: covered))
        if state == "disabled" { try expectLayout(covered == Set(paths)) }
        try record("settings-" + state, root: root, title: "Settings")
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
